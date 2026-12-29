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
//!   `{qso:u16, port:u8, mode:u8, desc_mode:u8, own\0, path}`, `SEND {qso:u16,
//!   pid:u8, data}` (pid 0 = the link's PID), `SEND_UI {port:u8, path\0, pid, data}`, `DISCONNECT {qso:u16,
//!   kind:u8}` ([`disconnect`]), `MONITOR_SET {on:u8}`. The `port` is the
//!   channel the app selected in the FRAME descriptor (+0x10) — the core routes the
//!   connect/UI to that port's channel. QSO numbers are assigned by the sidecar, so
//!   even `connect` needs no reply.
//! * **Pushes** (core → sidecar), first byte a tag: `RX {qso:u16, pid:u8, data}`,
//!   `LINK_STATE {qso:u16, state:u8}`, `CH_STATE {chan:u8, state:u8}`,
//!   `MONITOR {data}`, `RX_FRAME {port:u8, raw AX.25}` (every received frame, for
//!   the listen slots). The reader thread folds these into the mirror.

use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::callsign;
use crate::core::CoreClient;
use crate::protocol::FRAME_DESC_LEN;
use crate::routes::{Neighbour, Route};

/// Action tags (sidecar → core).
pub mod action {
    pub const INIT: u8 = 0x01;
    pub const CONNECT: u8 = 0x10;
    pub const SEND: u8 = 0x11;
    pub const SEND_UI: u8 = 0x12;
    pub const DISCONNECT: u8 = 0x14;
    pub const MONITOR_SET: u8 = 0x17;
    /// `{u16 qso; u8 pid}` (l2_set_pid)
    pub const SET_PID: u8 = 0x15;
    /// `{u8 port; own NUL; path}` (l2_resp_dm)
    pub const RESP_DM: u8 = 0x16;
    /// `{u16 qso; u16 ref}`: accept the pending incoming connect `ref` as `qso`
    /// (`l2_bef` func 2: UA).
    pub const ACCEPT: u8 = 0x18;
    /// `{u16 qso; u16 ref}`: refuse the pending incoming connect `ref` (DM).
    pub const REFUSE: u8 = 0x19;
    /// `{u16 qso; u16 ref}`: forget the pending incoming connect `ref`, no frame.
    pub const DROP: u8 = 0x1A;
    /// `{u16 a; u16 b}` (l2_set_link): cross-connect QSOs a and b.
    pub const SET_LINK: u8 = 0x1B;
    /// `{u8 port; raw on-air AX.25 frame}` (l2_tx_frame): send it as built.
    pub const TX_RAW: u8 = 0x1C;
    /// `{u8 chan; u16 mode LE}` (set_chmode): the channel's new port mode word.
    pub const SET_CHMODE: u8 = 0x1D;
    /// `{u16 qso}`: the client has consumed one received I-frame completely;
    /// the core holds the link back (RNR) while too many wait.
    pub const RX_DONE: u8 = 0x1E;
}

/// DISCONNECT `kind` byte: which `l2_bef` teardown the app asked for.
pub mod disconnect {
    /// func 4: DISC after all queued data is acknowledged.
    pub const GRACEFUL: u8 = 0;
    /// func 3: DM.
    pub const ABORT: u8 = 1;
    /// func 5: discard queued data, DISC at once.
    pub const DISCARD: u8 = 2;
    /// func 6: local release, nothing sent.
    pub const RELEASE: u8 = 3;
}

/// Push tags (core → sidecar).
pub mod push {
    pub const RX: u8 = 0x80;
    pub const LINK_STATE: u8 = 0x81;
    pub const CH_STATE: u8 = 0x82;
    pub const MONITOR: u8 = 0x83;
    pub const ROUTES: u8 = 0x84;
    /// `{u8 chan; ascii; NUL}`: the channel's get_ident text.
    pub const IDENT: u8 = 0x85;
    /// `{u8 port; raw on-air AX.25 frame}`: one frame received on `port` (every
    /// frame, not only monitored ones). Feeds the listen slots (`l2_get_ui`).
    pub const RX_FRAME: u8 = 0x86;
    /// `{u16 ref; u8 port; raw SABM}`: an incoming connect to one of the
    /// station's calls that no link answers. `ref` names it in ACCEPT/REFUSE; a
    /// repeated SABM from the same peer comes with the same `ref`.
    pub const INCOMING: u8 = 0x87;
    /// `{}`: the port states and idents (CH_STATE, IDENT) before it are complete.
    pub const READY: u8 = 0x88;
    /// `{u16 qso; u8 backlog; u8 flags}`: the QSO's I-frames queued or
    /// unacknowledged, and `0x08` (REJ outstanding) | `0x10` (peer busy).
    pub const TX_STATUS: u8 = 0x89;
    /// `{u8 chan; u16 mode LE}`: the channel's port mode word (get_chmode).
    pub const CH_MODE: u8 = 0x8A;
    /// `{u8 chan; u32 sent LE; u32 received LE}`: the channel's frame counts.
    pub const CH_FRAMES: u8 = 0x8B;
    /// `{u16 qso; u8 retries; u16 srtt_ticks LE}`: the link's retry count and
    /// smoothed round-trip time (100 ms ticks).
    pub const LINK_STATS: u8 = 0x8C;
}

/// The original's version and ident texts (measured), for
/// `[flexapi] identical_strings`. The core names an AXUDP port `AXIP UDP` then.
pub mod original_strings {
    pub const L2_VERSION_2002: &[u8] = b"3.3g";
    pub const L2_VERSION_2000: &[u8] = b"3.3g (WIN32)";
    pub const AXIP_IDENT: &[u8] = b"AXIP UDP";
    pub const AXIP_VERSION_2002: &[u8] = b"0.3";
    pub const AXIP_VERSION_2000: &[u8] = b"0.1";
    /// Channel 15, the kernel's loop channel (its version measured on 2002).
    pub const LOOP_IDENT: &[u8] = b"LOOP";
    pub const LOOP_VERSION: &[u8] = b"3.3g:4";
    /// Channel 16 (2002); its version text is empty.
    pub const APPL_IDENT: &[u8] = b"APPL";
}

/// Defaults for values the core has not reported (yet), in one place.
pub mod provisional {
    /// `l2_stat` func 4 before the core's first LINK_STATS for the QSO: a fresh
    /// link's SRTT in 100 ms ticks (40, measured); func 7 is it × 32.
    pub const SRTT_TICKS: u16 = 40;
    /// `l2_stat` func 8: the link's retry budget, 12 (measured 2002 after an
    /// exchange; the decrement rule is not known).
    pub const RETRY_BUDGET: i8 = 12;
}

/// Field offsets in the 96-byte FRAME descriptor, the record applications
/// exchange with the kernel (`build_frame`, `l2_init_qso`, `l2_get_f`, …;
/// laid out as the original `build_frame` fills it). `PEER` is the far end (flextalk reads it
/// with `strcall(l2_get_f(qso))`), `OWN` the local call/SSID; digis are
/// `DIGIS + i*7`.
pub(crate) mod desc {
    pub const PEER: usize = 0x00; // remote callsign (7-byte internal form)
    pub const OWN: usize = 0x07; // own callsign + SSID (7-byte internal form)
    pub const DIGI_COUNT: usize = 0x0E;
    pub const DIGI_INDEX: usize = 0x0F; // current/next digi; build_frame writes 0
    pub const PORT: usize = 0x10; // channel/port the app selects (≤0x10; verified)
    pub const MODE: usize = 0x11; // 1 = default; 0 => "immediate teardown" (_TODO: verify_)
    pub const PID: usize = 0x12; // set by l2_send_ui (verified client-side)
    pub const FRAME_TYPE: usize = 0x13; // 0x0A = UI (set by l2_send_ui)
    pub const PAYLOAD_LEN: usize = 0x1E; // u16, set by the app for l2_tx_frame
    pub const DIGIS: usize = 0x28; // up to 8, stride 7
    pub const MAX_DIGIS: usize = 8;
}

/// The sidecar's local mirror of core state. Reads are served from here.
#[derive(Default)]
pub struct State {
    /// The legacy (2000) name profile; else NT (2002). Some replies differ.
    pub legacy: bool,
    /// Answer the version and ident queries with the original's texts
    /// ([`original_strings`]) instead of FluxNet's.
    pub original_strings: bool,
    /// Per QSO: when its link last sent something, as far as the mirror sees
    /// (`l2_stat` func 5; see [`provisional`]).
    last_tx: HashMap<u16, Instant>,
    /// Per channel: (frames sent, frames received) as the core counts them
    /// (CH_FRAMES), and the values at the last `get_stat` reset.
    ch_frames: HashMap<u8, (u32, u32)>,
    ch_base: HashMap<u8, (u32, u32)>,
    /// Per QSO: (retries, SRTT in 100 ms ticks) from the core (LINK_STATS).
    link_stats: HashMap<u16, (u8, u16)>,
    next_qso: u16,
    /// Received I-frames per QSO, one `(PID, info, last)` per record
    /// (`l2_get_i` hands out one record per call). `last` is false for all but
    /// the final record of a frame that was split.
    rx: HashMap<u16, VecDeque<(u8, Vec<u8>, bool)>>,
    link_state: HashMap<u16, u8>,
    ch_state: HashMap<u8, u8>,
    /// The core has sent its initial port states and idents (READY push).
    ready: bool,
    /// Per-client monitor slots ([`MonitorSlot`]), keyed by the caller's `req_pid`.
    monitors: Vec<MonitorSlot>,
    routes: Vec<Route>,
    route_change: u32,
    params: HashMap<u8, [u16; 3]>, // chan → [chmode, txdelay, chbaud]
    /// Per-channel `get_ident` text (ASCII, without the NUL).
    idents: HashMap<u8, Vec<u8>>,
    /// The FRAME descriptor each QSO was opened with (`l2_get_f`, `l2_get_qnum`).
    qso_desc: HashMap<u16, [u8; FRAME_DESC_LEN]>,
    /// `get_mc` / `set_mc` register (7-byte internal call; 0 = unset).
    mc_call: [u8; callsign::CALL_LEN],
    /// The kernel's per-port heard lists (`l2_report_mh`), newest first.
    heard: HashMap<u8, VecDeque<HeardEntry>>,
    /// The kernel's listen slots ([`ListenSlot`]), at most [`MAX_LISTEN_SLOTS`].
    slots: Vec<ListenSlot>,
    /// Incoming connects given a QSO number but not yet accepted or refused:
    /// qso -> the core's `ref`.
    pending_in: HashMap<u16, u16>,
    /// QSOs from `l2_init_qso` that `l2_bef(1)` has not connected yet: qso ->
    /// the request's mode byte.
    pending_connect: HashMap<u16, u8>,
    /// Each QSO's `l2_init_qso` mode byte.
    qso_mode: HashMap<u16, u8>,
    /// Each QSO's PID for new TX buffers (`l2_set_pid`; 0xF0 after
    /// `l2_init_qso`).
    qso_pid: HashMap<u16, u8>,
    /// The kernel's TX buffers per QSO ([`TxBufs`]).
    tx: HashMap<u16, TxBufs>,
    /// Per QSO: (I-frames queued or unacknowledged, the `0x18` link flags that
    /// `l2_stat(0)` reports), from the core's TX_STATUS pushes plus our own
    /// commits since.
    tx_status: HashMap<u16, (u8, u8)>,
    /// QSOs with a disconnect requested (`l2_bef` 4/5).
    disc_req: std::collections::HashSet<u16>,
    /// Released QSOs (`l2_bef(6)`, descriptor mode 0): torn down;
    /// `l2_get_qnum` and `l2_stat` skip them.
    torn_down: std::collections::HashSet<u16>,
    /// Creation order of each QSO: the kernel's QSO list is newest first, and
    /// `l2_get_qnum` returns the first match.
    qso_seq: HashMap<u16, u64>,
    seq: u64,
    /// Per QSO: when its poll timer runs out ([`POLL_TIMEOUT`]).
    poll_until: HashMap<u16, Instant>,
    /// Per QSO: its last activity, for the idle release ([`IDLE_RELEASE`]).
    active_at: HashMap<u16, Instant>,
}

/// The QSO poll timer: 180 s. The original kernel keeps a QSO alive only while
/// an application polls it with `l2_stat(0, q)` (also at QSO creation and at
/// the first local release), and releases it locally, **sending no frame**,
/// when the timer runs out. Measured against the original FlexNet/32 (2000
/// kernel): after a hard kill of Paxon the link answered the peer's polls
/// until about 180 s after the last `l2_stat(0, q)`, then went silent.
pub const POLL_TIMEOUT: Duration = Duration::from_secs(180);
/// `l2_bef(0x12, q)` sets the poll timer to 3200 s (32000 ticks of 100 ms),
/// about 53 min. Paxon calls it on a graceful exit. Measured against the
/// original FlexNet/32 (2000 kernel): the QSO was released 3200.7 s after
/// `l2_bef(0x12, q)` (between ~3199.7 s and 3200.73 s, sampled at 1 s), the
/// peer's T3 polls answered until then.
pub const BEF12_TIMEOUT: Duration = Duration::from_secs(3200);
/// The idle release: the original kernel also releases a link that has had no
/// traffic (no frame received for it or sent by it) for 1800.1 s
/// (18001 ticks of 100 ms). FluxNet applies it to QSOs that are
/// neither connecting nor connected: the mirror does not see the link's
/// RR/T3 traffic, which keeps a live link's counter low in the kernel anyway
/// (with `t3` under 30 min; with a longer `t3` the kernel could release an idle
/// connected link that FluxNet keeps).
pub const IDLE_RELEASE: Duration = Duration::from_millis(0x4651 * 100);

/// The kernel's TX buffers of one QSO, as the original's TX buffer model
/// behaves (`l2_ialloc`, `l2_send_char`, `l2_puts`, `l2_send_frame`,
/// `l2_bef` func 7). `l2_ialloc` allocates buffers; `l2_send_char`/`l2_puts`
/// fill the first one, which moves to the
/// TX queue once full and another char comes; `l2_bef(7)` queues the partly
/// filled first buffer and drops the rest; `l2_send_frame` fills one buffer
/// with its record. Each queued buffer is one I-frame. Nothing reaches the
/// core before a buffer is queued.
#[derive(Default)]
struct TxBufs {
    /// The allocated buffers, the first being filled.
    bufs: VecDeque<TxBuf>,
    /// Output column, for `l2_puts`' tab expansion; reset by `\r`.
    col: u8,
}

struct TxBuf {
    cap: usize,
    /// The QSO's PID when the buffer was allocated.
    pid: u8,
    data: Vec<u8>,
}

/// A buffer moved to the TX queue: one I-frame `(PID, info)`.
type Commit = (u8, Vec<u8>);

/// Monitor slots: up to 20, as in the original kernel.
pub const MAX_MONITOR_SLOTS: usize = 20;
/// A slot with this many queued records is flushed, as in the original.
pub const MONITOR_QUEUE_MAX: usize = 1000;
/// `l2_set_monitor`'s filter config (`inlen 0x0d`).
pub const MONITOR_CFG_LEN: usize = 13;

/// One client's monitor slot: its `l2_set_monitor` filter and its record queue.
/// The kernel keys the slot by the request's `req_pid` (mailbox dword 1).
struct MonitorSlot {
    pid: u32,
    cfg: [u8; MONITOR_CFG_LEN],
    queue: VecDeque<Vec<u8>>,
}

/// Apply a slot's 13-byte filter (the `l2_set_monitor` (0x0F) filter config,
/// as the original applies it) to a
/// record: `None` = not for this slot, else the record as the slot gets it.
/// * `u16 @0` port mask: kept if `mask & (1 << (port & 31))`;
/// * `u8 @2` flags: bit 0 drops RR/RNR/REJ, bit 6 keeps `+0x1a` (else zeroed),
///   bit 7 = header only (payload dropped, `+0x1e` = 0);
/// * `u8 @3` direction mask: kept if `mask & (dir + 1)` (bit 0 RX, bit 1 TX);
/// * `@4` 7-byte call, off if byte 0 is 0: kept only if it matches the
///   source (`+0x07`) or destination (`+0x00`).
fn monitor_filter(cfg: &[u8; MONITOR_CFG_LEN], rec: &[u8]) -> Option<Vec<u8>> {
    let mask = u16::from_le_bytes([cfg[0], cfg[1]]) as u32;
    let port = (rec[desc::PORT] & 31) as u32;
    let (flags, dir_mask) = (cfg[2], cfg[3]);
    let ty = rec[desc::FRAME_TYPE];
    let call: [u8; callsign::CALL_LEN] = cfg[4..11].try_into().unwrap();
    if mask & (1 << port) == 0
        || (flags & 0x01 != 0 && (frame_type::RR..=frame_type::REJ).contains(&ty))
        || dir_mask & (rec[mon::DIR] + 1) == 0
        || (call[0] != 0
            && !call_matches(&call, &rec[desc::OWN..])
            && !call_matches(&call, &rec[desc::PEER..]))
    {
        return None;
    }
    let mut r = rec.to_vec();
    if flags & 0x40 == 0 {
        r[mon::PORT_BYTE] = 0;
    }
    if flags & 0x80 != 0 {
        let header = desc::DIGIS + rec[desc::DIGI_COUNT] as usize * callsign::CALL_LEN;
        r.truncate(header);
        r[desc::PAYLOAD_LEN..desc::PAYLOAD_LEN + 2].copy_from_slice(&[0, 0]);
    }
    Some(r)
}

/// One station in a port's heard list: when it was heard, its "report" flag
/// (for `l2_report_mh`), and its 7-byte call.
struct HeardEntry {
    call: [u8; callsign::CALL_LEN],
    at: Instant,
    report: bool,
}

/// A port's heard list holds at most 100 stations; a new one is not recorded
/// while it is full (as in the original).
pub const MAX_HEARD: usize = 100;

/// Heard entries are dropped 180 s after they were last heard. The original
/// ages one port's list at a time, each port about every 25 s (_inferred_
/// timing); here the list is aged whenever it is touched, so an entry can go up
/// to that much sooner than in the original.
pub const HEARD_MAX_AGE: Duration = Duration::from_secs(180);

/// Number of listen slots: 20, as in the original kernel (the first free one
/// is taken).
pub const MAX_LISTEN_SLOTS: usize = 20;

/// How long a poll keeps a listen slot listening: 10 s after the app's last
/// `l2_get_ui` (for received UI frames) or `l2_get_sabm` (for incoming
/// connects), as the original kernel behaves. (`get_tic` is a 100 ms tick; the
/// slot timers count once per second.)
pub const LISTEN_WINDOW: Duration = Duration::from_secs(10);

/// One listen slot: a callsign an app polls with `l2_get_ui` / `l2_get_sabm`,
/// its queued UI frames and incoming connects, and its two timers (here: the
/// times of the last polls).
struct ListenSlot {
    call: [u8; callsign::CALL_LEN],
    /// Last `l2_get_ui` poll (None = UI timer run out).
    ui_poll: Option<Instant>,
    /// Received UI frames for this call: `l2_get_ui` records, oldest first.
    uis: VecDeque<Vec<u8>>,
    /// Last `l2_get_sabm` poll (None = SABM timer run out).
    sabm_poll: Option<Instant>,
    /// Incoming connects for this call (their QSO numbers), oldest first.
    sabms: VecDeque<u16>,
}

impl ListenSlot {
    fn new(call: [u8; callsign::CALL_LEN]) -> Self {
        Self {
            call,
            ui_poll: None,
            uis: VecDeque::new(),
            sabm_poll: None,
            sabms: VecDeque::new(),
        }
    }
}

/// Is `t` (a last poll) still inside the [`LISTEN_WINDOW`] at `now`?
fn within_window(t: Option<Instant>, now: Instant) -> bool {
    t.is_some_and(|t| now.saturating_duration_since(t) <= LISTEN_WINDOW)
}

/// Does slot call `a` match call `b`, as the original compares them? The 6
/// characters must be equal, and the SSIDs (low nibble of byte 6) too unless
/// either byte 6 is 0 (never the case for the `0x30 | ssid` form).
fn call_matches(a: &[u8; callsign::CALL_LEN], b: &[u8]) -> bool {
    b.len() >= callsign::CALL_LEN
        && a[..6] == b[..6]
        && (a[6] == 0 || b[6] == 0 || (a[6] ^ b[6]) & 0x0F == 0)
}

/// `l2_stat(0)` link-state values (the low bits of what `l2_stat(0, q)`
/// returns to applications).
pub mod link {
    pub const DISCONNECTED: u8 = 1; // after teardown (0 = never connected)
    pub const CONNECTING: u8 = 2; // SABM sent, awaiting UA
    pub const CONNECTED: u8 = 5; // steady / info transfer
}

impl State {
    fn alloc_qso(&mut self) -> u16 {
        self.next_qso += 1;
        self.next_qso
    }
    /// Queue one received I-frame for `l2_get_i`. The kernel's RX parser takes
    /// at most [`MAX_RX_PAYLOAD`] (300) info bytes per frame and drops a longer
    /// frame entirely, so an app never gets a record over 300 bytes. FluxNet's
    /// links accept any size from a peer with a larger N1 (a test with 364
    /// bytes found them cut to 316 in the 320-byte record). Instead of
    /// dropping or cutting, a longer frame
    /// is delivered as consecutive records of at most 300 bytes, same PID
    /// (_inferred_ choice; the original would have dropped the frame).
    fn push_rx(&mut self, qso: u16, pid: u8, data: &[u8]) {
        let q = self.rx.entry(qso).or_default();
        let mut chunks = data.chunks(MAX_RX_PAYLOAD).peekable();
        while let Some(chunk) = chunks.next() {
            q.push_back((pid, chunk.to_vec(), chunks.peek().is_none()));
        }
    }
    /// The oldest received I-frame of `qso`, left queued: `l2_get_i` hands
    /// out the same record until `l2_bef(0x0f)` / `(0x11)` consumes it
    /// (measured against the original FlexNet/32, 2000 kernel: 4841 identical
    /// replies).
    fn peek_rx(&self, qso: u16) -> Option<(u8, Vec<u8>)> {
        let (pid, info, _) = self.rx.get(&qso)?.front()?;
        Some((*pid, info.clone()))
    }
    /// `l2_bef(0x0f)` / `(0x11)`: consume the oldest received I-frame. For a QSO
    /// set up with mode 0, 0x0f instead frees a raw-frame buffer FluxNet does
    /// not keep (as the 2002 kernel does), so only 0x11 consumes there.
    /// True when that ended a received I-frame (the core is told, `RX_DONE`).
    fn consume_rx(&mut self, qso: u16, func: u8) -> bool {
        if func == 0x0f && self.qso_mode.get(&qso) == Some(&0) {
            return false;
        }
        let taken = self.rx.get_mut(&qso).and_then(VecDeque::pop_front);
        taken.is_some_and(|(_, _, last)| last)
    }

    // ---- the TX buffer model (l2_ialloc / send_char / puts / bef 7 / send_frame)

    fn qso_live(&self, qso: u16) -> bool {
        self.qso_desc.contains_key(&qso) && !self.torn_down.contains(&qso)
    }

    /// The original's TX flow check: may the QSO take `need` more bytes now? Not if it is torn
    /// down or a disconnect is requested; else if its backlog `n` is 0, or its
    /// mode is 3, or (`need < 51` and `n < 2`), or (`n < 14` and the peer is not
    /// busy).
    fn tx_flow_ok(&self, qso: u16, need: i32) -> bool {
        if !self.qso_live(qso) || self.disc_req.contains(&qso) {
            return false;
        }
        let (n, flags) = self.tx_status.get(&qso).copied().unwrap_or((0, 0));
        n == 0
            || self.qso_mode.get(&qso) == Some(&3)
            || (need < 0x33 && n < 2)
            || (n < 0x0e && flags & 0x10 == 0)
    }

    /// `l2_ialloc(qso, len)`: make room for `len` more bytes.
    /// What the allocated buffers still hold counts first; if more is needed,
    /// QSOs of mode < 2 get `ceil(need / 256)` buffers of 256 bytes, others one
    /// buffer of `need` bytes; more than 10 buffers or more than 300 bytes per
    /// buffer, or a failed flow check, is refused (0). The original FlexNet/32
    /// answers `ialloc(q, 5)` = 1 (measured); the limits are _inferred_
    /// (_TODO: verify_ them against captures).
    fn ialloc(&mut self, qso: u16, len: u16) -> bool {
        if !self.qso_live(qso) {
            return false;
        }
        let mut need = len as i16 as i32;
        if let Some(t) = self.tx.get(&qso) {
            if let Some(first) = t.bufs.front() {
                need += first.data.len() as i32 - first.cap as i32;
                need -= t.bufs.iter().skip(1).map(|b| b.cap as i32).sum::<i32>();
            }
        }
        if need < 1 {
            return true;
        }
        let (count, size) = if self.qso_mode.get(&qso).copied().unwrap_or(1) < 2 {
            (((need - 1) >> 8) + 1, 256)
        } else {
            (1, need)
        };
        if count >= 11 || size >= 0x12d || !self.tx_flow_ok(qso, need) {
            return false;
        }
        let pid = self.qso_pid.get(&qso).copied().unwrap_or(0xF0);
        let t = self.tx.entry(qso).or_default();
        for _ in 0..count {
            t.bufs.push_back(TxBuf {
                cap: size as usize,
                pid,
                data: Vec::new(),
            });
        }
        true
    }

    /// Queue a buffer: one I-frame; the backlog grows by one.
    fn committed(&mut self, qso: u16, b: TxBuf) -> Commit {
        let e = self.tx_status.entry(qso).or_insert((0, 0));
        e.0 = e.0.saturating_add(1);
        (b.pid, b.data)
    }

    /// `l2_send_char(qso, ch)`: append to the first buffer. A
    /// full first buffer is queued first; with no buffer (left) the char is
    /// dropped. Returns (whether it was written, a buffer queued on the way).
    fn send_char(&mut self, qso: u16, ch: u8) -> (bool, Option<Commit>) {
        if !self.qso_live(qso) {
            return (false, None);
        }
        let full = match self.tx.get(&qso).and_then(|t| t.bufs.front()) {
            None => return (false, None),
            Some(f) => f.data.len() >= f.cap,
        };
        let mut done = None;
        if full {
            let t = self.tx.get_mut(&qso).expect("present");
            let b = t.bufs.pop_front().expect("front");
            let more = !t.bufs.is_empty();
            done = Some(self.committed(qso, b));
            if !more {
                return (false, done);
            }
        }
        let t = self.tx.get_mut(&qso).expect("present");
        t.bufs.front_mut().expect("front").data.push(ch);
        t.col = if ch == b'\r' {
            0
        } else {
            t.col.wrapping_add(1)
        };
        (true, done)
    }

    /// `l2_puts(qso, s)`: `send_char` per byte, `\t` as blanks
    /// up to the next multiple of 8 columns (at least one), `\n` as `\r`. (The
    /// kernel's tab loop would spin forever once the buffers run out; here it
    /// stops.)
    fn puts(&mut self, qso: u16, s: &[u8]) -> Vec<Commit> {
        let mut out = Vec::new();
        for &c in s {
            if c == b'\t' {
                loop {
                    let (ok, done) = self.send_char(qso, b' ');
                    out.extend(done);
                    let col = self.tx.get(&qso).map_or(0, |t| t.col);
                    if !ok || col & 7 == 0 {
                        break;
                    }
                }
            } else {
                let (_, done) = self.send_char(qso, if c == b'\n' { b'\r' } else { c });
                out.extend(done);
            }
        }
        out
    }

    /// Take the QSO's first allocated buffer and drop the others, keeping the
    /// column.
    fn take_first_buffer(&mut self, qso: u16) -> Option<TxBuf> {
        let t = self.tx.get_mut(&qso)?;
        let first = t.bufs.pop_front();
        t.bufs.clear();
        first
    }

    /// `l2_bef(7)`: queue the partly filled first buffer (cut to what it holds;
    /// an empty one is just freed) and drop the other allocated buffers.
    fn commit_partial(&mut self, qso: u16) -> Option<Commit> {
        let first = self.take_first_buffer(qso)?;
        if first.data.is_empty() {
            return None;
        }
        Some(self.committed(qso, first))
    }

    /// `l2_send_frame(qso, {len; PID; info})`: take the first
    /// allocated buffer (the others are dropped with it); if it holds at least
    /// `len` bytes, it carries this record (its own PID) as one I-frame; else
    /// the record is dropped. No buffer: dropped.
    fn send_frame(&mut self, qso: u16, pid: u8, info: &[u8]) -> Option<Commit> {
        if !self.qso_live(qso) {
            return None;
        }
        let first = self.take_first_buffer(qso)?;
        if first.cap < info.len() {
            return None;
        }
        let rec = TxBuf {
            cap: first.cap,
            pid,
            data: info.to_vec(),
        };
        Some(self.committed(qso, rec))
    }
    fn set_link_state(&mut self, qso: u16, st: u8) {
        self.link_state.insert(qso, st);
    }
    /// Reload `qso`'s poll timer to `d` from `now` (no-op for a released QSO).
    fn reload_poll(&mut self, qso: u16, now: Instant, d: Duration) {
        if self.qso_live(qso) {
            self.poll_until.insert(qso, now + d);
        }
    }
    /// `qso` saw traffic (the idle-release counter's reset).
    fn touch(&mut self, qso: u16, now: Instant) {
        if self.qso_live(qso) {
            self.active_at.insert(qso, now);
        }
    }
    /// Release `qso` locally, as `l2_bef(6)` does: nothing is sent, its TX
    /// buffers go, and it is torn down (`l2_get_qnum`/`l2_stat` skip it).
    fn release_local(&mut self, qso: u16) {
        self.tx.remove(&qso);
        self.pending_connect.remove(&qso);
        self.disc_req.remove(&qso);
        self.poll_until.remove(&qso);
        self.active_at.remove(&qso);
        self.torn_down.insert(qso);
    }
    /// The QSOs whose poll timer ran out, or that sat idle for
    /// [`IDLE_RELEASE`] while neither connecting nor connected: released here
    /// (no frame); the caller tells the core. A pending incoming connect is not
    /// a client QSO yet and is left to the listen slots.
    fn expire_qsos(&mut self, now: Instant) -> Vec<u16> {
        let mut gone: Vec<u16> = self
            .qso_desc
            .keys()
            .copied()
            .filter(|q| self.qso_live(*q) && !self.pending_in.contains_key(q))
            .filter(|q| {
                let polled_out = self.poll_until.get(q).is_some_and(|t| now > *t);
                let idle = self.link_state.get(q).copied().unwrap_or(0) & 7 < link::CONNECTING
                    && self
                        .active_at
                        .get(q)
                        .is_some_and(|t| now.duration_since(*t) >= IDLE_RELEASE);
                polled_out || idle
            })
            .collect();
        gone.sort_unstable();
        for q in &gone {
            self.release_local(*q);
        }
        gone
    }
    /// `l2_init_qso` as the original kernel behaves:
    /// * port > 16, more than 8 digis, or `+0x0f > +0x0e` -> 0;
    /// * a QSO matching the descriptor ([`State::find_qso`]) is reused (same
    ///   number) or replaced by a new one; when the original reuses it is not
    ///   known exactly, so a matching QSO is reused here while it is not
    ///   connecting or connected (state < 2), else a new one is opened
    ///   (_TODO: verify_);
    /// * new and reused QSOs start in link state 0 (`l2_stat(0)` = 0 until
    ///   `l2_bef(1)` sends the SABM);
    /// * descriptor `+0x11 == 0` releases the QSO at once: 0.
    fn init_qso(&mut self, d: &[u8], now: Instant) -> u16 {
        if d.len() < FRAME_DESC_LEN
            || d[desc::PORT] > 0x10
            || d[desc::DIGI_COUNT] > 8
            || d[desc::DIGI_INDEX] > d[desc::DIGI_COUNT]
        {
            return 0;
        }
        let found = self.find_qso(d);
        let qso = if found != 0 && self.link_state.get(&found).copied().unwrap_or(0) & 7 < 2 {
            found
        } else {
            let q = self.alloc_qso();
            let mut stored = [0u8; FRAME_DESC_LEN];
            stored.copy_from_slice(&d[..FRAME_DESC_LEN]);
            self.qso_desc.insert(q, stored);
            self.seq += 1;
            self.qso_seq.insert(q, self.seq);
            self.torn_down.remove(&q);
            q
        };
        self.link_state.insert(qso, 0);
        self.qso_pid.insert(qso, 0xF0);
        self.disc_req.remove(&qso);
        if d[desc::MODE] == 0 {
            self.torn_down.insert(qso);
            return 0;
        }
        // QSO creation reloads the poll timer.
        self.reload_poll(qso, now, POLL_TIMEOUT);
        self.touch(qso, now);
        qso
    }
    /// `l2_get_qnum`'s match rule, as both original kernels behave: the first
    /// QSO in the (newest-first) list that is not torn
    /// down and has the request's port `+0x10`, digi count `+0x0e`, repeated
    /// index `+0x0f`, peer `+0x00`, own call `+0x07` and every digi; calls
    /// compare as in [`call_matches`]. The link state is not tested: a
    /// disconnected QSO matches too. 0 if none.
    fn find_qso(&self, d: &[u8]) -> u16 {
        if d.len() < FRAME_DESC_LEN {
            return 0;
        }
        let same = |s: &[u8; FRAME_DESC_LEN]| {
            let n = d[desc::DIGI_COUNT] as usize;
            let call = |off: usize| {
                let a: [u8; 7] = s[off..off + 7].try_into().unwrap();
                call_matches(&a, &d[off..off + 7])
            };
            s[desc::PORT] == d[desc::PORT]
                && s[desc::DIGI_COUNT] == d[desc::DIGI_COUNT]
                && s[desc::DIGI_INDEX] == d[desc::DIGI_INDEX]
                && call(desc::PEER)
                && call(desc::OWN)
                && (0..n.min(desc::MAX_DIGIS)).all(|i| call(desc::DIGIS + 7 * i))
        };
        self.qso_desc
            .iter()
            .filter(|(q, s)| !self.torn_down.contains(q) && same(s))
            .max_by_key(|(q, _)| self.qso_seq.get(q).copied().unwrap_or(0))
            .map_or(0, |(q, _)| *q)
    }
    fn set_ch_state(&mut self, chan: u8, st: u8) {
        self.ch_state.insert(chan, st);
    }
    /// The channel's L1 state bits as `ch_state` reports them: masked with
    /// 0x78 (legacy) or 0x7B (NT); an unbound channel reads 0.
    fn ch_state(&self, chan: u8) -> u8 {
        let mask = if self.legacy { 0x78 } else { 0x7B };
        // the kernel's own channels 15 (loop) and 16 need no CSMA (measured: 8)
        let builtin = if chan == 15 || chan == 16 { 0x08 } else { 0 };
        self.ch_state.get(&chan).copied().unwrap_or(builtin) & mask
    }
    /// FlexNet `l2_stat(func=0)` link status: the link state ([`link`]) plus
    /// the `0x18` flags (REJ pending, peer busy, from TX_STATUS), OR'd with
    /// `0x40` when an I-frame is queued for reading (as the original
    /// returns it).
    fn link_stat(&self, qso: u16) -> u16 {
        let flags = self.tx_status.get(&qso).map_or(0, |s| s.1 & 0x18) as u16;
        let base = *self.link_state.get(&qso).unwrap_or(&0) as u16 + flags;
        let has_rx = self.rx.get(&qso).is_some_and(|q| !q.is_empty());
        if has_rx {
            base | 0x40
        } else {
            base
        }
    }
    /// Offer one trace record to every monitor slot: each slot keeps it if its
    /// filter passes; a slot that reaches [`MONITOR_QUEUE_MAX`] records is
    /// dropped (as in the original).
    /// Returns whether any slot took it.
    fn push_monitor(&mut self, rec: &[u8]) -> bool {
        let mut taken = false;
        for slot in &mut self.monitors {
            if let Some(r) = monitor_filter(&slot.cfg, rec) {
                slot.queue.push_back(r);
                taken = true;
            }
        }
        self.monitors.retain(|m| m.queue.len() < MONITOR_QUEUE_MAX);
        taken
    }
    fn monitor_slot(&mut self, pid: u32) -> Option<&mut MonitorSlot> {
        self.monitors.iter_mut().find(|m| m.pid == pid)
    }
    /// `l2_set_monitor`: find or allocate the caller's slot and set its filter.
    fn set_monitor(&mut self, pid: u32, cfg: &[u8]) -> bool {
        if self.monitor_slot(pid).is_none() {
            if self.monitors.len() >= MAX_MONITOR_SLOTS {
                return false;
            }
            self.monitors.push(MonitorSlot {
                pid,
                cfg: [0; MONITOR_CFG_LEN],
                queue: VecDeque::new(),
            });
        }
        let slot = self.monitor_slot(pid).expect("just ensured");
        let n = cfg.len().min(MONITOR_CFG_LEN);
        slot.cfg = [0; MONITOR_CFG_LEN];
        slot.cfg[..n].copy_from_slice(&cfg[..n]);
        true
    }
    /// `l2_clr_monitor` / `ax_exit`: free the caller's slot and its queue.
    fn clr_monitor(&mut self, pid: u32) {
        self.monitors.retain(|m| m.pid != pid);
    }
    /// The QSO a frame belongs to: the live QSO with this peer and own call
    /// (record `+0x24`; found as `l2_get_qnum` finds the answering
    /// descriptor). 0 if none.
    fn qso_of(&self, peer: &[u8], own: &[u8]) -> u16 {
        let mut d = [0u8; FRAME_DESC_LEN];
        d[desc::PEER..desc::PEER + 7].copy_from_slice(&peer[..7]);
        d[desc::OWN..desc::OWN + 7].copy_from_slice(&own[..7]);
        self.find_qso(&d)
    }
    fn set_routes(&mut self, routes: Vec<Route>) {
        self.routes = routes;
        self.route_change = self.route_change.wrapping_add(1);
    }
    /// The current AX.25 routes (for the axroute region writer).
    pub fn routes(&self) -> &[Route] {
        &self.routes
    }
    /// The region generation counter (axr_chk polls it).
    pub fn route_change(&self) -> u32 {
        self.route_change
    }
    fn param_get(&self, chan: u8, kind: u8) -> u16 {
        self.params
            .get(&chan)
            .and_then(|p| p.get(kind as usize))
            .copied()
            .unwrap_or(0)
    }
    fn param_set(&mut self, chan: u8, kind: u8, value: u16) {
        let entry = self.params.entry(chan).or_insert([0; 3]);
        if let Some(slot) = entry.get_mut(kind as usize) {
            *slot = value;
        }
    }

    // ---- heard list (l2_report_mh) ---------------------------------------------

    /// The heard-list bookkeeping for one received frame, as the original
    /// kernel does it: first the station
    /// it goes to next, with the report flag off; for SABM, DISC and UI frames
    /// that entry is not made at all (with node mode off the own-call
    /// exception never applies). Then the station it was heard from, flag on.
    fn record_heard(&mut self, port: u8, rx: &RxFrame, now: Instant) {
        let t = rx.frame_type;
        if ![frame_type::SABM, frame_type::DISC, frame_type::UI].contains(&t) {
            self.heard_one(port, rx.next, false, now);
        }
        self.heard_one(port, rx.heard, true, now);
    }

    /// Enter one station: a station already listed (same 6 characters; the SSID is
    /// not compared) moves to the head with the new time, flag and SSID;
    /// otherwise it is added at the head while the list has room.
    fn heard_one(&mut self, port: u8, call: [u8; callsign::CALL_LEN], report: bool, now: Instant) {
        let list = self.heard.entry(port).or_default();
        list.retain(|e| now.saturating_duration_since(e.at) < HEARD_MAX_AGE);
        match list.iter().position(|e| e.call[..6] == call[..6]) {
            Some(i) => {
                list.remove(i);
            }
            None if list.len() >= MAX_HEARD => return,
            None => {}
        }
        list.push_front(HeardEntry {
            call,
            at: now,
            report,
        });
    }

    /// `l2_report_mh(port)` (0x2F): the newest station on the
    /// port's list whose report flag is set, the flag cleared; None if none.
    fn report_mh(&mut self, port: u8, now: Instant) -> Option<[u8; callsign::CALL_LEN]> {
        let list = self.heard.get_mut(&port)?;
        list.retain(|e| now.saturating_duration_since(e.at) < HEARD_MAX_AGE);
        let e = list.iter_mut().find(|e| e.report)?;
        e.report = false;
        Some(e.call)
    }

    // ---- listen slots ----------------------------------------------------------

    /// The slot listening for `call`, if any (calls are unique per slot: one is
    /// only allocated when none matches).
    fn slot_mut(&mut self, call: &[u8]) -> Option<&mut ListenSlot> {
        self.slots.iter_mut().find(|s| call_matches(&s.call, call))
    }

    /// The slot for `call`, allocated if there is none and one is free
    /// (all 20 in use -> None, the poll just returns nothing).
    fn slot_for(&mut self, call: [u8; callsign::CALL_LEN]) -> Option<&mut ListenSlot> {
        let i = match self.slots.iter().position(|s| call_matches(&s.call, &call)) {
            Some(i) => i,
            None if self.slots.len() < MAX_LISTEN_SLOTS => {
                self.slots.push(ListenSlot::new(call));
                self.slots.len() - 1
            }
            None => return None,
        };
        self.slots.get_mut(i)
    }

    /// The slot timers running out (once per second in the original; here
    /// before every request, see [`CoreClient::tick`]): a UI timer at 0 drops the
    /// slot's queued UI frames; a SABM timer below `0x6fe` refuses (`l2_bef` 3)
    /// every connect still queued; a slot with both timers at 0 is freed.
    /// Returns the refused `(qso, ref)`s, for REFUSE actions.
    fn expire_slots(&mut self, now: Instant) -> Vec<(u16, u16)> {
        let mut refused = Vec::new();
        for s in &mut self.slots {
            if !within_window(s.ui_poll, now) {
                s.ui_poll = None;
                s.uis.clear();
            }
            if !within_window(s.sabm_poll, now) {
                s.sabm_poll = None;
                for qso in s.sabms.drain(..) {
                    if let Some(r) = self.pending_in.remove(&qso) {
                        refused.push((qso, r));
                    }
                }
            }
        }
        self.slots
            .retain(|s| s.ui_poll.is_some() || s.sabm_poll.is_some());
        refused
    }

    /// `l2_get_sabm` (0x05) for `call`: reload the slot's SABM
    /// timer (allocating the slot on the first poll) and dequeue the oldest
    /// incoming connect's QSO number, 0 if none.
    fn get_sabm(&mut self, call: &[u8], now: Instant) -> u16 {
        let call = callsign::encode_bytes(call);
        if call[0] == b' ' {
            return 0;
        }
        match self.slot_for(call) {
            Some(slot) => {
                slot.sabm_poll = Some(now);
                slot.sabms.pop_front().unwrap_or(0)
            }
            None => 0,
        }
    }

    /// An incoming SABM: if the slot for its
    /// destination is listening (polled within the window), give it a QSO
    /// number, store the reply descriptor (from the RX descriptor:
    /// `+0x00` = the peer, `+0x07` = our call, digis in reverse order) for
    /// `l2_get_f`, and queue it. As in the original, the QSO starts in link
    /// state 0, so `l2_stat(0)` reads 0 until the app
    /// accepts. A repeated SABM (same `ref`) is not queued twice (the original
    /// finds its QSO already in the slot's queue). Returns whether it was queued
    /// ("Connect Request").
    fn offer_sabm(&mut self, r: u16, port: u8, rx: &RxFrame, now: Instant) -> bool {
        if rx.frame_type != frame_type::SABM
            || rx.repeated != rx.digis.len()
            || self.pending_in.values().any(|&p| p == r)
        {
            return false;
        }
        match self.slot_mut(&rx.dest) {
            Some(slot) if within_window(slot.sabm_poll, now) => {}
            _ => return false,
        }
        // init_qso(reply descriptor, mode 1): reuses the QSO of an earlier
        // connect with the same addresses
        let mut d = reply_descriptor(&rx_descriptor(port, rx));
        d[desc::MODE] = 1;
        let qso = self.init_qso(&d, now);
        if qso == 0 {
            return false;
        }
        self.pending_connect.remove(&qso);
        self.qso_mode.insert(qso, 1);
        self.pending_in.insert(qso, r);
        match self.slot_mut(&rx.dest) {
            Some(slot) if !slot.sabms.contains(&qso) => slot.sabms.push_back(qso),
            _ => {}
        }
        true
    }

    /// `l2_get_ui` (0x07) for `call`: reload the slot's UI timer
    /// (allocating the slot on the first poll) and hand out the oldest queued UI
    /// record. A call that parses empty (first character a space) is ignored.
    fn get_ui(&mut self, call: &[u8], now: Instant) -> Option<Vec<u8>> {
        let call = callsign::encode_bytes(call);
        if call[0] == b' ' {
            return None;
        }
        let slot = self.slot_for(call)?;
        if !within_window(slot.ui_poll, now) {
            slot.uis.clear(); // the timer ran out since the last poll
        }
        slot.ui_poll = Some(now);
        slot.uis.pop_front()
    }

    /// A received UI frame: queue it for the
    /// slot listening for its destination, if that slot's UI timer runs. Only a
    /// frame whose digipeaters have all repeated it counts (`desc[0x0f] ==
    /// desc[0x0e]`). Returns whether it was queued ("Unproto Received").
    fn offer_ui(&mut self, port: u8, rx: &RxFrame, now: Instant) -> bool {
        if rx.frame_type != frame_type::UI
            || rx.repeated != rx.digis.len()
            || rx.info_len > MAX_RX_PAYLOAD
        {
            return false;
        }
        let rec = ui_record(port, rx);
        match self.slot_mut(&rx.dest) {
            Some(slot) if within_window(slot.ui_poll, now) => {
                slot.uis.push_back(rec);
                true
            }
            _ => false,
        }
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

/// What kind of push was folded in (drives the platform notifier).
pub enum PushKind {
    Other,
    Monitor,
    Routes,
    /// Received I-frame data for a QSO.
    QsoData,
    /// A QSO's link state changed.
    QsoState,
    /// A channel's state changed.
    ChannelState,
    /// A received UI frame was queued in a listen slot (`l2_get_ui`).
    Unproto,
    /// An incoming connect was queued in a listen slot (`l2_get_sabm`).
    ConnectRequest,
}

/// The kernel's notification events, by name (each gets the server's profile
/// prefix). As the original NT kernel provides them: null-DACL,
/// **manual-reset** events, pulsed (`PulseEvent`) by the kernel. Paxon
/// 2.0.0.1114 opens exactly the first six with
/// `OpenEventA(SYNCHRONIZE, FALSE, name)` and keeps the handles without
/// checking them, so they must exist.
pub mod events {
    /// RX I-frames delivered to a QSO (apps then read with `l2_get_i`).
    pub const QSO_DATA: &str = "FlexNet QSO Data";
    /// Any QSO link-state change (apps then read `l2_stat(0, q)`).
    pub const QSO_STATE_CHANGE: &str = "FlexNet QSO State Change";
    /// An incoming SABM was queued in a listen slot (apps then read
    /// `l2_get_sabm`).
    pub const CONNECT_REQUEST: &str = "FlexNet Connect Request";
    /// An incoming UI was queued in a listen slot (apps then read `l2_get_ui`).
    pub const UNPROTO_RECEIVED: &str = "FlexNet Unproto Received";
    /// A per-channel (L1) state change (apps then read `ch_state`).
    pub const CHANNEL_STATE: &str = "FlexNet Channel State";
    /// A frame for the node module (FLXNOD32). Created, never pulsed: FluxNet
    /// reports node mode off (`check_node` = 0).
    pub const NODE_FRAME: &str = "FlexNet Node Frame";
    /// All events the server creates (manual-reset).
    pub const ALL: [&str; 6] = [
        QSO_DATA,
        QSO_STATE_CHANGE,
        CONNECT_REQUEST,
        UNPROTO_RECEIVED,
        CHANNEL_STATE,
        NODE_FRAME,
    ];
    // "FlexNet Digi", in Paxon's strings, is not a kernel object: it is the
    // display name of Paxon's pseudo-port for channel 0x10.
}

/// Platform hooks the reader fires after folding a push into the mirror: on
/// Windows, signal `FlexNet Trace Data` (so flxtrace wakes), rewrite the axroute
/// region + signal `Route Change`, and pulse the [`events`]. A no-op elsewhere
/// and in tests.
pub trait Notify {
    fn on_monitor(&self) {}
    fn on_routes(&self, _state: &State) {}
    /// Pulse [`events::QSO_DATA`].
    fn on_qso_data(&self) {}
    /// Pulse [`events::QSO_STATE_CHANGE`].
    fn on_qso_state(&self) {}
    /// Pulse [`events::CHANNEL_STATE`].
    fn on_channel_state(&self) {}
    /// Pulse [`events::UNPROTO_RECEIVED`].
    fn on_unproto(&self) {}
    /// Pulse [`events::CONNECT_REQUEST`].
    fn on_connect_request(&self) {}
}

/// A do-nothing notifier (tests / non-Windows dry runs).
pub struct NoNotify;
impl Notify for NoNotify {}

/// Read core→sidecar pushes from `r` (production: the Port stdin), fold each into
/// the mirror, and fire the matching [`Notify`] hook. Runs on its own thread;
/// returns when the stream closes.
pub fn run_reader<R: Read>(mut r: R, state: SharedState, notify: &dyn Notify) {
    let mut len = [0u8; 4];
    while r.read_exact(&mut len).is_ok() {
        let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
        if r.read_exact(&mut body).is_err() {
            break;
        }
        match apply_push(&body, &state) {
            PushKind::Monitor => notify.on_monitor(),
            PushKind::Routes => notify.on_routes(&state.lock().unwrap()),
            PushKind::QsoData => notify.on_qso_data(),
            PushKind::QsoState => notify.on_qso_state(),
            PushKind::ChannelState => notify.on_channel_state(),
            PushKind::Unproto => notify.on_unproto(),
            PushKind::ConnectRequest => notify.on_connect_request(),
            PushKind::Other => {}
        }
    }
}

/// The sidecar's shutdown path: run [`run_reader`] until the core closes the
/// stream, then call `on_close` exactly once.
///
/// The Port's stdin reaching EOF (or failing) means the station closed the Port
/// or the BEAM is gone. Then the shim has no core to drive and must exit. The
/// binary passes `std::process::exit` here, because its main thread sits in
/// the Win32 serve loop (`WaitForSingleObject(…, INFINITE)`) and never sees
/// the pipe close. Without this the shim outlived the station (release
/// 41974951622 on Windows 11: it kept running ~7 min after `stop.bat`).
pub fn run_reader_then<R: Read>(
    r: R,
    state: SharedState,
    notify: &dyn Notify,
    on_close: impl FnOnce(),
) {
    run_reader(r, state, notify);
    on_close();
}

/// Fold one push into the mirror; returns its [`PushKind`].
fn apply_push(body: &[u8], state: &SharedState) -> PushKind {
    apply_push_at(body, state, Instant::now())
}

/// [`apply_push`] at a given time (the listen-slot timers compare against it).
fn apply_push_at(body: &[u8], state: &SharedState, now: Instant) -> PushKind {
    let Some((&tag, rest)) = body.split_first() else {
        return PushKind::Other;
    };
    let mut st = state.lock().unwrap();
    match tag {
        // RX_FRAME = {u8 port; raw AX.25 frame}: every received frame.
        push::RX_FRAME if !rest.is_empty() => match parse_rx(&rest[1..]) {
            Some(rx) => {
                st.record_heard(rest[0], &rx, now);
                if st.offer_ui(rest[0], &rx, now) {
                    PushKind::Unproto
                } else {
                    PushKind::Other
                }
            }
            None => PushKind::Other,
        },
        // INCOMING = {u16 ref; u8 port; raw SABM}
        push::INCOMING if rest.len() >= 3 => match parse_rx(&rest[3..]) {
            Some(rx) if st.offer_sabm(u16_le(rest), rest[2], &rx, now) => PushKind::ConnectRequest,
            _ => PushKind::Other,
        },
        // RX = {u16 qso; u8 PID; info}
        push::RX if rest.len() >= 3 => {
            if rest.len() == 3 {
                return PushKind::Other; // no data, nothing to announce
            }
            st.push_rx(u16_le(rest), rest[2], &rest[3..]);
            st.touch(u16_le(rest), now);
            PushKind::QsoData
        }
        // The kernel pulses on a link-state *change* only.
        push::LINK_STATE if rest.len() >= 3 => {
            let qso = u16_le(rest);
            st.last_tx.insert(qso, now);
            let changed = st.link_state.get(&qso) != Some(&rest[2]);
            st.set_link_state(qso, rest[2]);
            st.touch(qso, now);
            if changed {
                PushKind::QsoState
            } else {
                PushKind::Other
            }
        }
        push::CH_STATE if rest.len() >= 2 => {
            let changed = st.ch_state.get(&rest[0]) != Some(&rest[1]);
            st.set_ch_state(rest[0], rest[1]);
            if changed {
                PushKind::ChannelState
            } else {
                PushKind::Other
            }
        }
        // MONITOR = {u8 port; u8 dir (0 rx, 1 tx); raw AX.25 frame}
        push::MONITOR if rest.len() >= 2 => match trace_record(rest[0], rest[1], &rest[2..]) {
            Some(mut rec) => {
                // +0x24: the QSO it belongs to (RX: we are the destination)
                let (peer, own) = if rest[1] == 0 {
                    (desc::OWN, desc::PEER)
                } else {
                    (desc::PEER, desc::OWN)
                };
                let qso = st.qso_of(&rec[peer..peer + 7], &rec[own..own + 7]);
                let at = mon::QSO;
                // +0x24: 0 in the 2000 build; the QSO (0 for none) in the 2002 one
                let field = if st.legacy { 0 } else { qso };
                rec[at..at + 2].copy_from_slice(&field.to_le_bytes());
                if st.push_monitor(&rec) {
                    PushKind::Monitor
                } else {
                    PushKind::Other
                }
            }
            None => PushKind::Other, // not a decodable AX.25 frame, or too long
        },
        push::TX_STATUS if rest.len() >= 4 => {
            st.last_tx.insert(u16_le(rest), now);
            st.tx_status.insert(u16_le(rest), (rest[2], rest[3]));
            st.touch(u16_le(rest), now);
            PushKind::Other
        }
        push::READY => {
            st.ready = true;
            PushKind::Other
        }
        push::CH_FRAMES if rest.len() >= 9 => {
            let n = |i: usize| u32::from_le_bytes([rest[i], rest[i + 1], rest[i + 2], rest[i + 3]]);
            st.ch_frames.insert(rest[0], (n(1), n(5)));
            PushKind::Other
        }
        push::LINK_STATS if rest.len() >= 5 => {
            st.link_stats
                .insert(u16_le(rest), (rest[2], u16_le(&rest[3..])));
            PushKind::Other
        }
        push::CH_MODE if rest.len() >= 3 => {
            st.param_set(rest[0], crate::protocol::param::CHMODE, u16_le(&rest[1..]));
            PushKind::Other
        }
        push::IDENT if !rest.is_empty() => {
            let text = rest[1..].split(|&b| b == 0).next().unwrap_or(&[]);
            st.idents.insert(rest[0], text.to_vec());
            PushKind::Other
        }
        push::ROUTES => {
            st.set_routes(decode_routes(rest));
            PushKind::Routes
        }
        _ => PushKind::Other,
    }
}

/// Decode a `ROUTES` push body: repeated `[dest\0][neighbour\0][metric][type]`,
/// where a neighbour of `#N` is local port N (else a callsign).
fn decode_routes(body: &[u8]) -> Vec<Route> {
    let mut routes = Vec::new();
    let mut rest = body;
    while !rest.is_empty() {
        let (dest, r1) = split_cstr(rest);
        if dest.is_empty() {
            break;
        }
        let (nb, r2) = split_cstr(r1);
        if r2.len() < 2 {
            break;
        }
        let (metric, route_type) = (r2[0], r2[1]);
        rest = &r2[2..];
        let neighbour = match nb.strip_prefix('#') {
            Some(p) => Neighbour::Port(p.parse().unwrap_or(0)),
            None => Neighbour::Call(nb),
        };
        routes.push(Route {
            dest,
            neighbour,
            metric,
            route_type,
        });
    }
    routes
}

fn split_cstr(b: &[u8]) -> (String, &[u8]) {
    match b.iter().position(|&c| c == 0) {
        Some(i) => (String::from_utf8_lossy(&b[..i]).into_owned(), &b[i + 1..]),
        None => (String::from_utf8_lossy(b).into_owned(), &b[b.len()..]),
    }
}

/// A [`CoreClient`] that reads from the mirror and emits actions to the core.
pub struct BridgedCore {
    actions: Arc<dyn ActionOut>,
    state: SharedState,
    started: std::time::Instant,
    /// `req_pid` of the request being served (keys the monitor slots).
    caller: u32,
    /// How long `ax_init` waits for the core's READY (default 2 s).
    pub ready_wait: Duration,
    /// Signals the kernel's Device State event (`l1_sp`); set by the server.
    pub device_state: Option<Box<dyn Fn() + Send>>,
}

impl BridgedCore {
    pub fn new(actions: Arc<dyn ActionOut>, state: SharedState) -> Self {
        Self {
            actions,
            state,
            started: std::time::Instant::now(),
            caller: 0,
            ready_wait: Duration::from_secs(2),
            device_state: None,
        }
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
    /// The timers at `now`: the listen slots (refuse the connects of a slot
    /// that stopped listening with DM, as the original does) and
    /// the QSO poll/idle timers (release locally: DISCONNECT kind 3, nothing
    /// on air). The serve loop also ticks when no request comes, so a dead
    /// client's QSOs run out.
    pub(crate) fn tick_at(&mut self, now: Instant) {
        let (refused, gone) = {
            let mut st = self.lock();
            (st.expire_slots(now), st.expire_qsos(now))
        };
        for (qso, r) in refused {
            self.emit_pending(action::REFUSE, qso, r);
        }
        for qso in gone {
            let mut r = qso.to_le_bytes().to_vec();
            r.push(disconnect::RELEASE);
            self.emit(action::DISCONNECT, &r);
        }
    }
    /// `l2_bef(1)`'s connect: CONNECT = `{u16 qso LE; u8 port; u8 mode; u8
    /// desc_mode; char own[]; NUL; char path[]}` from the descriptor the QSO
    /// was set up with; the QSO is now connecting (2).
    fn connect(&mut self, qso: u16) {
        let (d, mode) = {
            let mut st = self.lock();
            if st.torn_down.contains(&qso) {
                return;
            }
            let (Some(d), Some(mode)) = (
                st.qso_desc.get(&qso).copied(),
                st.pending_connect.remove(&qso),
            ) else {
                return;
            };
            st.link_state.insert(qso, link::CONNECTING);
            (d, mode)
        };
        let path = decode_path(&d);
        let own = callsign::decode(&d[desc::OWN..desc::OWN + callsign::CALL_LEN]);
        let (port, desc_mode) = (d[desc::PORT], d[desc::MODE]);
        let mut rest = qso.to_le_bytes().to_vec();
        rest.extend_from_slice(&[port, mode, desc_mode]);
        rest.extend_from_slice(own.trim().as_bytes());
        rest.push(0);
        rest.extend_from_slice(path.as_bytes());
        self.emit(action::CONNECT, &rest);
    }

    /// SEND = `{u16 qso; u8 pid; data}`, one per queued TX buffer (one I-frame).
    fn send_commits(&self, qso: u16, commits: impl IntoIterator<Item = Commit>) {
        for (pid, data) in commits {
            let mut r = qso.to_le_bytes().to_vec();
            r.push(pid);
            r.extend_from_slice(&data);
            self.emit(action::SEND, &r);
        }
    }

    /// ACCEPT / REFUSE = `{u16 qso; u16 ref}`.
    fn emit_pending(&self, tag: u8, qso: u16, r: u16) {
        let mut b = qso.to_le_bytes().to_vec();
        b.extend_from_slice(&r.to_le_bytes());
        self.emit(tag, &b);
    }
}

impl CoreClient for BridgedCore {
    /// `ax_init` (0x36). The original kernel only answers whether it is
    /// running: it resets nothing, so one app's
    /// `ax_init` never touches another app's QSOs, queues or slots. Here the
    /// mirror is left alone too. The core sends the port states and idents when
    /// the shim starts, followed by READY; an `ax_init` that comes before READY
    /// asks again (INIT) and waits for it (at most [`BridgedCore::ready_wait`]),
    /// so the app's first `ch_active`/`ch_state`/`get_ident` see the ports
    /// (Paxon test report 2026-11-05 #2, S2: `ch_active` read 0 right after
    /// `ax_init`).
    fn ax_init(&mut self) -> u8 {
        if !self.lock().ready {
            self.emit(action::INIT, &[]);
            let deadline = Instant::now() + self.ready_wait;
            while !self.lock().ready && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(5));
            }
        }
        1
    }

    /// `ax_exit` (0x01): the kernel frees the caller's monitor slot (by its
    /// `req_pid`, as for `l2_clr_monitor`), and nothing else.
    fn ax_exit(&mut self) {
        self.clr_monitor();
    }

    fn build_frame(&mut self, own: &[u8], path: &[u8]) -> [u8; FRAME_DESC_LEN] {
        build_descriptor(own, path)
    }

    /// CONNECT = `{u16 qso LE; u8 port; u8 mode; u8 desc_mode; char own[]; NUL;
    /// char path[]}`. `own` is the descriptor's `+0x07` (the app's chosen call and
    /// SSID); `mode` is the request byte (1 = connect, from `l2_fconnect`);
    /// `desc_mode` is `+0x11`. The core decides what to do with them.
    /// `l2_init_qso` (0x16): set up (or reuse) the QSO per the kernel
    /// ([`State::init_qso`]); nothing is sent yet. The connect itself (CONNECT
    /// to the core, SABM on air) is `l2_bef(1)`, as in both kernels
    /// (`l2_fconnect` = `l2_init_qso` + `l2_bef(1)`).
    fn init_qso(&mut self, d: &[u8], mode: u8) -> u16 {
        let mut st = self.lock();
        let qso = st.init_qso(d, Instant::now());
        if qso != 0 {
            st.pending_connect.insert(qso, mode);
            st.qso_mode.insert(qso, mode);
        }
        qso
    }

    /// `l2_bef(func, qso)` (0x19). Funcs 1-6 behave alike in both original
    /// kernels (FLEXCTL 2000 and flexnet.dll 2002):
    /// * 1 = connect (SABM) -> CONNECT for a QSO set up by `l2_init_qso`.
    /// * 2 = accept an incoming connect (UA) -> ACCEPT, for a QSO from
    ///   `l2_get_sabm` that is still pending.
    /// * 3 = refuse/abort: DM -> DISCONNECT kind 1.
    /// * 4 = graceful disconnect: DISC once every queued I-frame is sent and
    ///   acknowledged -> DISCONNECT kind 0.
    /// * 5 = discard the TX queue (unsent and unacknowledged), then DISC at once
    ///   -> DISCONNECT kind 2.
    /// * 6 = local release: nothing is sent, the QSO is gone -> DISCONNECT kind 3.
    /// * 0x12 = set the poll timer to [`BEF12_TIMEOUT`];
    /// * others: semantics only _inferred_, no-op.
    ///
    /// On a pending incoming connect (link state 0, not yet accepted): 2 ->
    /// ACCEPT, 3 -> REFUSE (DM; the original answers DM in every state). 4
    /// and 5 send nothing in state 0 (the state stays 0), and 6 releases
    /// without a frame, so all three -> DROP: forgotten, no frame (a repeated
    /// SABM is offered again, as the original re-queues it).
    fn bef(&mut self, func: u8, val: u16) {
        let pending = self.lock().pending_in.get(&val).copied();
        if let Some(r) = pending {
            let tag = match func {
                2 => action::ACCEPT,
                3 => action::REFUSE,
                4..=6 => action::DROP,
                _ => return,
            };
            self.lock().pending_in.remove(&val);
            self.emit_pending(tag, val, r);
            return;
        }
        if func == 1 {
            self.connect(val);
            return;
        }
        if func == 0x0f || func == 0x11 {
            if self.lock().consume_rx(val, func) {
                self.emit(action::RX_DONE, &val.to_le_bytes());
            }
            return;
        }
        if func == 7 {
            let done = self.lock().commit_partial(val);
            self.send_commits(val, done);
            return;
        }
        if func == 0x12 {
            // Set the poll timer to ~53 min (Paxon's graceful exit; measured).
            self.lock().reload_poll(val, Instant::now(), BEF12_TIMEOUT);
            return;
        }
        {
            // 4 and 5 set the disconnect request, which stops l2_ialloc;
            // 5 and 6 free the TX buffers.
            let mut st = self.lock();
            if matches!(func, 4 | 5) {
                st.disc_req.insert(val);
            }
            if matches!(func, 5 | 6) {
                st.tx.remove(&val);
            }
        }
        if func == 6 {
            self.lock().release_local(val);
        }
        let kind = match func {
            3 => disconnect::ABORT,
            4 => disconnect::GRACEFUL,
            5 => disconnect::DISCARD,
            6 => disconnect::RELEASE,
            _ => return,
        };
        let mut r = val.to_le_bytes().to_vec();
        r.push(kind);
        self.emit(action::DISCONNECT, &r);
    }

    /// `l2_ialloc` (0x08): the kernel's buffer allocation ([`State::ialloc`]),
    /// served from the mirror.
    fn ialloc(&mut self, qso: u16, len: u16) -> bool {
        self.lock().ialloc(qso, len)
    }

    /// `l2_send_frame` (0x17): the record goes into an allocated buffer
    /// ([`State::send_frame`]) and out as one I-frame; without one it is dropped.
    fn send_frame(&mut self, qso: u16, pid: u8, info: &[u8]) {
        let done = self.lock().send_frame(qso, pid, info);
        self.send_commits(qso, done);
    }

    /// `l2_send_char` (0x0A): into the allocated buffer ([`State::send_char`]).
    fn send_char(&mut self, qso: u16, ch: u8) {
        let (_, done) = self.lock().send_char(qso, ch);
        self.send_commits(qso, done);
    }

    /// `l2_tx_frame` (0x15): build the on-air frame from the descriptor as the
    /// kernel's builder does ([`on_air_frame`]) and send it raw (TX_RAW
    /// `{port; frame}`). The core checks that the source is one of the
    /// station's calls. Returns the builder's result (see [`TxBuild`]).
    fn tx_frame(&mut self, desc: &[u8], payload: &[u8]) -> bool {
        match on_air_frame(desc, payload) {
            TxBuild::Frame(raw) => {
                let mut r = vec![desc[desc::PORT]];
                r.extend_from_slice(&raw);
                self.emit(action::TX_RAW, &r);
                true
            }
            TxBuild::Ignored => true,
            TxBuild::TooLong => false,
        }
    }

    /// `l2_puts` (0x09): into the allocated buffers ([`State::puts`]).
    fn puts(&mut self, qso: u16, s: &[u8]) {
        let done = self.lock().puts(qso, s);
        self.send_commits(qso, done);
    }

    fn get_i(&mut self, qso: u16) -> Option<(u8, Vec<u8>)> {
        self.lock().peek_rx(qso)
    }

    fn get_f(&mut self, qso: u16) -> Option<[u8; FRAME_DESC_LEN]> {
        self.lock().qso_desc.get(&qso).copied()
    }

    fn get_qnum(&mut self, d: &[u8]) -> u16 {
        self.lock().find_qso(d)
    }

    fn check_path(&mut self, _spec: &str) -> u16 {
        1
    }

    fn get_sabm(&mut self, call: &[u8]) -> u16 {
        self.lock().get_sabm(call, Instant::now())
    }

    fn get_ui(&mut self, call: &[u8]) -> Option<Vec<u8>> {
        self.lock().get_ui(call, Instant::now())
    }

    fn mc_call(&mut self) -> [u8; 7] {
        self.lock().mc_call
    }

    fn set_mc_call(&mut self, call: [u8; 7]) {
        self.lock().mc_call = call;
    }

    /// `l2_set_link` (0x35) -> SET_LINK `{u16 a; u16 b}`: the core forwards
    /// what either QSO receives to the other.
    fn set_link(&mut self, a: u16, b: u16) {
        let mut r = a.to_le_bytes().to_vec();
        r.extend_from_slice(&b.to_le_bytes());
        self.emit(action::SET_LINK, &r);
    }

    fn report_mh(&mut self, port: u8) -> Option<[u8; callsign::CALL_LEN]> {
        self.lock().report_mh(port, Instant::now())
    }

    /// Run the timers now ([`BridgedCore::tick_at`]).
    fn tick(&mut self) {
        self.tick_at(Instant::now());
    }

    /// `l2_stat(func, val)` (0x1A), per the selectors both original kernels
    /// answer. Status = the value.
    /// * `func < 0x20`: QSO `val`; 0 if it does not exist or is torn down.
    ///   - 0: the link state plus the `0x18` flags, `| 0x40` with RX data
    ///     queued (the `0x18` bits, REJ pending / peer busy, from TX_STATUS);
    ///   - 2: the byte `l2_init_qso` sets to 2 (meaning undetermined; 2 here);
    ///   - 6: length of the first queued RX I-frame (what `l2_get_i` returns);
    ///   - 9: number of queued RX I-frames;
    ///   - 10: the channel-access state: **0 = may send** (measured 0 on an
    ///     idle, connected link against the original FlexNet/32; vector
    ///     `measured.l2_stat_10_3`). FluxNet's channels queue frames at any time:
    ///     0;
    ///   - 1: the TX backlog, I-frames queued or not yet acknowledged (the
    ///     core's TX_STATUS pushes plus the buffers queued since);
    ///   - 3 (retransmits), 4/7 (SRTT), 5 (activity timer), 8 (retries): link
    ///     internals the mirror does not have: 0 (_TODO_).
    /// * `func >= 0x20`: channel `val`. 0x21 = entries in the heard list, 0x28 =
    ///   `ch_state & 0x70`, 0x22-0x26 = the 10-minute statistics (not kept: 0),
    ///   any other = the number of QSOs on the channel.
    fn stat(&mut self, func: u8, val: u16) -> u16 {
        let mut st = self.lock();
        if func < 0x20 {
            let exists = st.qso_desc.contains_key(&val) || st.link_state.contains_key(&val);
            if !exists || st.torn_down.contains(&val) {
                return 0;
            }
            // l2_stat(0, q) is the QSO's only keep-alive: it reloads the 180 s
            // poll timer (both kernels; a restarted client that finds the QSO
            // again with l2_get_qnum keeps it alive this way).
            if func == 0 {
                st.reload_poll(val, Instant::now(), POLL_TIMEOUT);
            }
            let rx = st.rx.get(&val);
            return match func {
                0 => st.link_stat(val),
                1 => st.tx_status.get(&val).map_or(0, |t| t.0 as u16),
                2 => 2,
                3 => st
                    .link_stats
                    .get(&val)
                    .map_or(0, |s| s.0 as i8 as i16 as u16),
                4 => st
                    .link_stats
                    .get(&val)
                    .map_or(provisional::SRTT_TICKS, |s| s.1),
                5 => st.last_tx.get(&val).map_or(0, |t| {
                    (t.elapsed().as_millis() / 100).min(u16::MAX as u128) as u16
                }),
                7 => {
                    st.link_stats
                        .get(&val)
                        .map_or(provisional::SRTT_TICKS, |s| s.1)
                        << 5
                }
                8 => provisional::RETRY_BUDGET as u16,
                // 1 while channel access holds the link's channel (DCD on a
                // half-duplex channel); ipax sends only on 0.
                10 => {
                    let chan = st.qso_desc.get(&val).map_or(0, |d| d[desc::PORT]);
                    let l1 = st.ch_state.get(&chan).copied().unwrap_or(0);
                    (l1 & 0x10 != 0 && l1 & 0x08 == 0) as u16
                }
                6 => rx
                    .and_then(|q| q.front())
                    .map_or(0, |(_, d, _)| d.len() as u16),
                9 => rx.map_or(0, |q| q.len() as u16),
                _ => 0,
            };
        }
        let chan = val as u8;
        match func {
            0x21 => st.heard.get(&chan).map_or(0, |l| l.len() as u16),
            0x22..=0x26 => 0,
            0x28 => (st.ch_state(chan) & 0x70) as u16,
            _ => st
                .qso_desc
                .iter()
                .filter(|(q, d)| d[desc::PORT] == chan && !st.torn_down.contains(q))
                .count() as u16,
        }
    }

    fn ch_state(&mut self, chan: u8) -> u8 {
        self.lock().ch_state(chan)
    }

    fn set_pid(&mut self, qso: u16, pid: u8) {
        self.lock().qso_pid.insert(qso, pid);
        let mut r = qso.to_le_bytes().to_vec();
        r.push(pid);
        self.emit(action::SET_PID, &r);
    }

    /// `l2_resp_dm` (0x1B): DM to `+0x00` from `+0x07` via the digis, on port
    /// `+0x10` (the descriptor's addressing, as for a connect).
    fn resp_dm(&mut self, d: &[u8]) {
        let own = d
            .get(desc::OWN..desc::OWN + callsign::CALL_LEN)
            .map(callsign::decode)
            .unwrap_or_default();
        let mut r = vec![d.get(desc::PORT).copied().unwrap_or(0)];
        r.extend_from_slice(own.trim().as_bytes());
        r.push(0);
        r.extend_from_slice(decode_path(d).as_bytes());
        self.emit(action::RESP_DM, &r);
    }

    /// `get_tic` (0x0D): the original kernel's tick counter, a 100 ms tick.
    /// Here it counts from the sidecar's start and wraps at 16 bits.
    fn get_tic(&mut self) -> u16 {
        (self.started.elapsed().as_millis() / 100) as u16
    }

    /// `chused` (0x3C): 1 if the station serves this channel (it has an ident
    /// from ax_init), else 0. The original's meaning ("channel in use?", NT) is
    /// only partly known (_TODO: verify_).
    /// `chused`: 1 iff the channel (< 16) has a driver bound, and always for the
    /// loop channel 15.
    fn chused(&mut self, chan: u8) -> u8 {
        (chan == 15 || (chan < 16 && self.lock().ch_state.contains_key(&chan))) as u8
    }

    /// `ch_active`: the channel has a driver (the core reported its state);
    /// the loop channel 15 always (measured: 15 → 1, 16 → 0).
    fn ch_active(&mut self, chan: u8) -> u8 {
        (chan == 15 || self.lock().ch_state.contains_key(&chan)) as u8
    }

    /// `get_stat`: dword 3 = frames sent, dword 4 = frames received on the
    /// channel (measured, 2002); a reset clears before the copy, so that read
    /// is all zeros.
    fn get_stat(&mut self, chan: u8, reset: bool) -> [u32; 10] {
        let mut st = self.lock();
        let (sent, recv) = st.ch_frames.get(&chan).copied().unwrap_or((0, 0));
        if reset {
            st.ch_base.insert(chan, (sent, recv));
        }
        let (bs, br) = st.ch_base.get(&chan).copied().unwrap_or((0, 0));
        let mut w = [0u32; 10];
        w[3] = sent.wrapping_sub(bs);
        w[4] = recv.wrapping_sub(br);
        w
    }

    fn l1_sp(&mut self) {
        if let Some(f) = &self.device_state {
            f();
        }
    }

    /// `get_ident` (0x25): the channel's ident as a NUL-terminated ASCII string in
    /// the 20 bytes the client reads (the original server writes `strlen + 1`
    /// bytes of the driver's ident). At most 19
    /// characters; unknown channel -> empty string.
    fn get_ident(&mut self, chan: u8) -> [u8; 20] {
        let mut rec = [0u8; 20];
        let st = self.lock();
        let text = match (st.original_strings, chan) {
            (true, 15) => Some(original_strings::LOOP_IDENT.to_vec()),
            (true, 16) => Some(original_strings::APPL_IDENT.to_vec()),
            _ => st.idents.get(&chan).cloned(),
        };
        if let Some(text) = text {
            let n = text.len().min(19);
            rec[..n].copy_from_slice(&text[..n]);
        }
        rec
    }

    fn l2_version(&self) -> Vec<u8> {
        let st = self.state.lock().unwrap();
        let mut v = if !st.original_strings {
            format!("FluxNet {}", crate::core::version()).into_bytes()
        } else if st.legacy {
            original_strings::L2_VERSION_2000.to_vec()
        } else {
            original_strings::L2_VERSION_2002.to_vec()
        };
        v.push(0);
        v
    }

    fn l1_version(&mut self, chan: u8) -> Vec<u8> {
        let st = self.lock();
        if !st.original_strings {
            // the channel driver's version: the client reads at most 19 chars,
            // so the version alone ("FluxNet " is in the kernel version)
            return crate::core::version().as_bytes().to_vec();
        }
        match chan {
            15 => original_strings::LOOP_VERSION.to_vec(),
            16 => vec![],
            _ if st.idents.get(&chan).map(Vec::as_slice) == Some(original_strings::AXIP_IDENT) => {
                if st.legacy {
                    original_strings::AXIP_VERSION_2000.to_vec()
                } else {
                    original_strings::AXIP_VERSION_2002.to_vec()
                }
            }
            _ => vec![],
        }
    }

    fn param_get(&mut self, chan: u8, kind: u8) -> u16 {
        self.lock().param_get(chan, kind)
    }

    fn param_set(&mut self, chan: u8, kind: u8, value: u16) {
        self.lock().param_set(chan, kind, value);
        // the port mode word takes effect in the core (x, -, s, u, ...)
        if kind == crate::protocol::param::CHMODE {
            let v = value.to_le_bytes();
            self.emit(action::SET_CHMODE, &[chan, v[0], v[1]]);
        }
    }

    /// `l2_set_monitor` (0x0F): the caller's monitor slot gets this filter
    /// (allocated on the first call; 0 if all 20 are taken). The core taps
    /// frames while any slot exists.
    fn set_monitor(&mut self, cfg: &[u8]) -> bool {
        let ok = self.lock().set_monitor(self.caller, cfg);
        if ok {
            self.emit(action::MONITOR_SET, &[1]);
        }
        ok
    }

    /// `l2_chk_monitor` (0x11): does the caller still have a monitor slot? Not
    /// "data waiting" (the original answers whether the caller's `req_pid`
    /// has a slot); apps re-register when it reads 0.
    fn chk_monitor(&mut self) -> bool {
        let pid = self.caller;
        self.lock().monitor_slot(pid).is_some()
    }

    /// `l2_get_monitor` (0x12): dequeue the caller's oldest record.
    fn get_monitor(&mut self) -> Vec<u8> {
        let pid = self.caller;
        self.lock()
            .monitor_slot(pid)
            .and_then(|m| m.queue.pop_front())
            .unwrap_or_default()
    }

    /// `l2_clr_monitor` (0x10): free the caller's slot; the core stops tracing
    /// when no slot is left.
    fn clr_monitor(&mut self) {
        let left = {
            let mut st = self.lock();
            st.clr_monitor(self.caller);
            st.monitors.len()
        };
        if left == 0 {
            self.emit(action::MONITOR_SET, &[0]);
        }
    }

    fn set_caller(&mut self, pid: u32) {
        self.caller = pid;
    }
}

// --- helpers -----------------------------------------------------------------
fn u16_le(v: &[u8]) -> u16 {
    u16::from_le_bytes([v[0], v[1]])
}

/// Monitor-record offsets beyond the FRAME descriptor's ([`desc`]).
pub(crate) mod mon {
    pub const ADDR_MODE: usize = 0x11;
    pub const COMMAND: usize = 0x14;
    pub const PF: usize = 0x15;
    pub const NR: usize = 0x16;
    pub const NS: usize = 0x17;
    pub const DAMA: usize = 0x18;
    pub const DIR: usize = 0x19;
    pub const PORT_BYTE: usize = 0x1a;
    pub const QSO: usize = 0x24;
}

/// The `l2_get_monitor` (0x12) record for one frame: the 96-byte FRAME header
/// (`0x28 + 7n` bytes used), then the payload at `0x28 + 7n`. The layout is
/// what the original kernel hands out for received and sent frames, and what
/// both renderers, flxtrace and Paxon, read. `raw` is the on-air
/// frame (no FCS), `dir` 0 = received, 1 = sent.
///
/// | off | value |
/// |---|---|
/// | `+0x00` / `+0x07` | on-air destination / source (RX and TX alike) |
/// | `+0x0e` / `+0x0f` | digi count / digis that have repeated it |
/// | `+0x10` | port |
/// | `+0x11` | address mode: 0 = the C-bits are equal (v1), 1 = they differ (v2) |
/// | `+0x12` | PID (I and UI) |
/// | `+0x13` | [`frame_type`] |
/// | `+0x14` | command (destination C-bit): RX `0x80`; TX `0x01` (I) / `0x80` (else), measured |
/// | `+0x15` | P/F: RX `0x10`; TX `0x40` (command P) / `0x01` (response F), measured |
/// | `+0x16` / `+0x17` | N(R) (`control >> 5`, every type) / N(S) (I frames only) |
/// | `+0x18` | 1 = DAMA (source SSID bit `0x20` clear) |
/// | `+0x19` | direction |
/// | `+0x1e` | u16 payload length (I/UI: the info; else the bytes after the control) |
/// | `+0x24` | u16 QSO (set by the reader, from the mirror) |
/// | `+0x28 + 7i` | digis |
///
/// Not produced: address mode 2 (FlexNet compressed link frames: FluxNet has
/// none); `+0x1a`, the driver's per-port header byte (0; the filter zeroes it
/// anyway unless flag `0x40`); `+0x26`; and the original's stale N(S) on non-I
/// frames (0 here). The core re-encodes tapped frames, so the C-bits come out
/// AX.25 v2 and the DAMA bit clear-of-DAMA (_TODO: pass the raw bytes through
/// from the channels for exact v1/DAMA flags_). `None` if `raw` does not parse,
/// or has more than 8 digis or more than 300 payload bytes (the producer drops
/// those).
pub fn trace_record(port: u8, dir: u8, raw: &[u8]) -> Option<Vec<u8>> {
    let rx = parse_rx(raw)?;
    if rx.info_len > MAX_RX_PAYLOAD {
        return None;
    }
    let base = desc::DIGIS + rx.digis.len() * callsign::CALL_LEN;
    // the RX parser's descriptor: addresses, type, mode, command/P-F, N(R)/N(S), DAMA
    let mut rec = rx_descriptor(port, &rx)[..base].to_vec();
    let pf = rx.control & 0x10 != 0;
    if dir != 0 {
        // TX: the kernel's working descriptor, measured (2000 kernel, oracle
        // stage 1, vector monitor.tx_rules): command 0x01 on I frames, 0x80 on
        // SABM/DISC; P/F 0x40 on SABM/DISC (P), 0x01 on DM (F). Only zero vs
        // non-zero is a contract; other frame types follow the same split
        // (command with P -> 0x40, response with F -> 0x01; _inferred_).
        rec[mon::COMMAND] = match (rx.dest_c, rx.frame_type) {
            (false, _) => 0,
            (true, frame_type::I) => 0x01,
            (true, _) => 0x80,
        };
        rec[mon::PF] = match (pf, rx.dest_c) {
            (false, _) => 0,
            (true, true) => 0x40,
            (true, false) => 0x01,
        };
    }
    rec[mon::DIR] = dir;
    rec.extend_from_slice(rx.payload);
    Some(rec)
}

/// The kernel's frame-type numbers, as applications see them in a
/// descriptor's `+0x13` (received frames, monitor records, `l2_tx_frame`). The
/// same numbering serves TX and RX; 5 = SABM and 10 = UI matter for the listen
/// slots. 0 = a frame type outside that table (SREJ, SABME, …).
pub mod frame_type {
    pub const I: u8 = 1;
    pub const RR: u8 = 2;
    pub const RNR: u8 = 3;
    pub const REJ: u8 = 4;
    pub const SABM: u8 = 5;
    pub const DISC: u8 = 6;
    pub const DM: u8 = 7;
    pub const UA: u8 = 8;
    pub const FRMR: u8 = 9;
    pub const UI: u8 = 10;
}

/// One received on-air AX.25 frame (no FCS), split as the original kernel
/// splits it: callsigns in the internal 7-byte form, the digipeaters, and how
/// many of them have repeated it.
pub(crate) struct RxFrame<'a> {
    pub dest: [u8; callsign::CALL_LEN],
    pub src: [u8; callsign::CALL_LEN],
    pub digis: Vec<[u8; callsign::CALL_LEN]>,
    /// Digipeaters with the H-bit ("has been repeated") set: descriptor
    /// `+0x0f`.
    pub repeated: usize,
    /// [`frame_type`] code (0 = not in the table).
    pub frame_type: u8,
    /// The control byte.
    pub control: u8,
    /// The destination's and the source's C-bit (SSID octet bit 7).
    pub dest_c: bool,
    pub src_c: bool,
    /// DAMA: the source SSID octet's bit `0x20` is clear.
    pub dama: bool,
    /// PID of an I or UI frame.
    pub pid: Option<u8>,
    /// The info field (I/UI), at most [`MAX_RX_PAYLOAD`] bytes.
    pub payload: &'a [u8],
    /// The info field's length before that cut.
    pub info_len: usize,
    /// The station it was heard from: the last digipeater that repeated it,
    /// else the source (the "heard from" call of the heard list).
    pub heard: [u8; callsign::CALL_LEN],
    /// The station it goes to next: the first digipeater that has not repeated
    /// it yet, else the destination.
    pub next: [u8; callsign::CALL_LEN],
}

/// The original kernel drops a received frame whose info field is longer than
/// 300 bytes, so no listen slot gets one; the
/// client's `l2_get_ui` and `l2_get_monitor` buffers are sized for it. The trace
/// cuts longer payloads to 300 instead (as it always has).
pub const MAX_RX_PAYLOAD: usize = 300;

/// Parse a received frame. `None` without a complete address field or control
/// byte, or with more than 8 digipeaters (the RX parser rejects those).
pub(crate) fn parse_rx(raw: &[u8]) -> Option<RxFrame<'_>> {
    let mut addrs: Vec<[u8; callsign::CALL_LEN]> = Vec::new();
    let mut repeated_flags = Vec::new();
    let mut ssid_octets = Vec::new();
    let mut i = 0;
    loop {
        let a = raw.get(i..i + 7)?;
        let mut call = [b' '; callsign::CALL_LEN];
        for (k, b) in a[..6].iter().enumerate() {
            call[k] = b >> 1;
        }
        call[6] = 0x30 | ((a[6] >> 1) & 0x0F);
        addrs.push(call);
        repeated_flags.push(a[6] & 0x80 != 0);
        ssid_octets.push(a[6]);
        i += 7;
        if a[6] & 0x01 != 0 {
            break;
        }
        if addrs.len() == 2 + desc::MAX_DIGIS {
            return None;
        }
    }
    if addrs.len() < 2 {
        return None;
    }
    let control = *raw.get(i)?;
    i += 1;
    let frame_type = classify(control);
    let pid = if matches!(frame_type, frame_type::I | frame_type::UI) {
        let p = *raw.get(i)?;
        i += 1;
        Some(p)
    } else {
        None
    };
    let info = &raw[i.min(raw.len())..];
    let payload = &info[..info.len().min(MAX_RX_PAYLOAD)];

    let digis = addrs.split_off(2);
    let repeated = repeated_flags[2..].iter().filter(|&&h| h).count();
    let heard = digis
        .iter()
        .zip(&repeated_flags[2..])
        .rev()
        .find(|(_, &h)| h)
        .map_or(addrs[1], |(d, _)| *d);
    let next = digis.get(repeated).copied().unwrap_or(addrs[0]);
    Some(RxFrame {
        dest: addrs[0],
        src: addrs[1],
        digis,
        repeated,
        frame_type,
        control,
        dest_c: ssid_octets[0] & 0x80 != 0,
        src_c: ssid_octets[1] & 0x80 != 0,
        dama: ssid_octets[1] & 0x20 == 0,
        pid,
        payload,
        info_len: info.len(),
        heard,
        next,
    })
}

/// The [`frame_type`] of a control byte (P/F ignored).
fn classify(control: u8) -> u8 {
    if control & 0x01 == 0 {
        return frame_type::I;
    }
    if control & 0x03 == 0x01 {
        return match control & 0x0C {
            0x00 => frame_type::RR,
            0x04 => frame_type::RNR,
            0x08 => frame_type::REJ,
            _ => 0,
        };
    }
    match control & 0xEF {
        0x2F => frame_type::SABM,
        0x43 => frame_type::DISC,
        0x0F => frame_type::DM,
        0x63 => frame_type::UA,
        0x87 => frame_type::FRMR,
        0x03 => frame_type::UI,
        _ => 0,
    }
}

/// The 96-byte descriptor of a received frame, as applications get it
/// (`l2_get_ui` records, the listen slots): `+0x00` = **destination**,
/// `+0x07` = **source** (the on-air order), `+0x0e` digi count, `+0x0f`
/// repeated digis, `+0x10` port, `+0x12` PID (I/UI), `+0x13` [`frame_type`],
/// `+0x1e` info length, digis at `+0x28`. Also `+0x11` address mode (C-bits
/// differ = 1), `+0x14` command (`destSSID & 0x80`), `+0x15` P/F
/// (`ctl & 0x10`), `+0x16` N(R), `+0x17` N(S) (I frames only) and `+0x18`
/// DAMA, as in the monitor records (vector `l2_get_ui.hit`). Not filled:
/// `+0x20` (the server's payload pointer).
pub(crate) fn rx_descriptor(port: u8, rx: &RxFrame) -> [u8; FRAME_DESC_LEN] {
    let mut d = [0u8; FRAME_DESC_LEN];
    d[desc::PEER..desc::PEER + 7].copy_from_slice(&rx.dest);
    d[desc::OWN..desc::OWN + 7].copy_from_slice(&rx.src);
    d[desc::DIGI_COUNT] = rx.digis.len() as u8;
    d[desc::DIGI_INDEX] = rx.repeated as u8;
    d[desc::PORT] = port;
    d[desc::PID] = rx.pid.unwrap_or(0);
    d[desc::FRAME_TYPE] = rx.frame_type;
    d[mon::ADDR_MODE] = (rx.dest_c != rx.src_c) as u8;
    d[mon::COMMAND] = if rx.dest_c { 0x80 } else { 0 };
    d[mon::PF] = rx.control & 0x10;
    d[mon::NR] = rx.control >> 5;
    if rx.frame_type == frame_type::I {
        d[mon::NS] = (rx.control & 0x0E) >> 1;
    }
    d[mon::DAMA] = rx.dama as u8;
    d[desc::PAYLOAD_LEN..desc::PAYLOAD_LEN + 2]
        .copy_from_slice(&(rx.payload.len() as u16).to_le_bytes());
    for (k, digi) in rx.digis.iter().enumerate() {
        let off = desc::DIGIS + k * callsign::CALL_LEN;
        d[off..off + 7].copy_from_slice(digi);
    }
    d
}

/// The descriptor for answering a received frame, as the original builds it.
/// The first 0x28 bytes are copied, then `+0x00`/`+0x07` are swapped, the digi
/// list is put in reverse order, and `+0x0f` = digis − repeated (0 for a frame that every
/// digi has repeated).
pub(crate) fn reply_descriptor(rx: &[u8; FRAME_DESC_LEN]) -> [u8; FRAME_DESC_LEN] {
    let mut d = [0u8; FRAME_DESC_LEN];
    d[..desc::DIGIS].copy_from_slice(&rx[..desc::DIGIS]);
    d[desc::PEER..desc::PEER + 7].copy_from_slice(&rx[desc::OWN..desc::OWN + 7]);
    d[desc::OWN..desc::OWN + 7].copy_from_slice(&rx[desc::PEER..desc::PEER + 7]);
    let n = (rx[desc::DIGI_COUNT] as usize).min(desc::MAX_DIGIS);
    let done = rx[desc::DIGI_INDEX];
    d[desc::DIGI_INDEX] = if (done as usize) < n {
        n as u8 - done
    } else {
        0
    };
    for k in 0..n {
        let from = desc::DIGIS + (n - 1 - k) * callsign::CALL_LEN;
        let to = desc::DIGIS + k * callsign::CALL_LEN;
        d[to..to + 7].copy_from_slice(&rx[from..from + 7]);
    }
    d
}

/// Size of the `l2_get_ui` reply the client reads: `0x18c` = the 96-byte
/// descriptor + 300 payload bytes (the original Flxapi32.dll's `l2_get_ui`
/// reads that many).
pub const REC_GET_UI_LEN: usize = 0x18C;

/// The `l2_get_ui` (0x07) record for a received UI frame: the frame's RX
/// descriptor, then the payload at `+0x60`. The original server writes the
/// descriptor (`digis*7 + 0x28` bytes) at reply `+0`, and the `+0x1e` payload
/// bytes at reply `+0x60` (mailbox `+0x2d0`); the client then
/// points `+0x20` at its own `+0x60` copy when `+0x1e != 0`. Zero-padded to
/// [`REC_GET_UI_LEN`].
pub(crate) fn ui_record(port: u8, rx: &RxFrame) -> Vec<u8> {
    let mut rec = vec![0u8; REC_GET_UI_LEN];
    rec[..FRAME_DESC_LEN].copy_from_slice(&rx_descriptor(port, rx));
    rec[FRAME_DESC_LEN..FRAME_DESC_LEN + rx.payload.len()].copy_from_slice(rx.payload);
    rec
}

/// `build_frame` (0x14): the 96-byte FRAME descriptor from the two request
/// strings, `s1` = own call, `s2` = `"PEER [V|VIA] [port] DIGI …"`, as the
/// original FLEXCTL 2000 builds it (node mode off; _inferred_ token rules,
/// checked against measured vectors):
///
/// | off | value |
/// |---|---|
/// | `+0x00` | peer = first token of `s2` (7 × `0x20` if `s2` is empty) |
/// | `+0x07` | own call = `s1` |
/// | `+0x0e` | digi count (0–8) |
/// | `+0x0f` | 0 |
/// | `+0x10` | port: 0, or a 1–2-digit number `< 16` given as the first via-element |
/// | `+0x11` | 1 |
/// | `+0x28 + 7i` | digipeaters |
///
/// Everything else is zero (FLEXCTL leaves stale bytes; zeroing is the spec's
/// safer choice). Tokens are separated by `,`, space, `\t`, `\n`, `\r` or NUL; a
/// token whose encoded form starts `"V "` or `"VIA "` is the "via" keyword and
/// skipped.
fn build_descriptor(own: &[u8], path: &[u8]) -> [u8; FRAME_DESC_LEN] {
    let mut d = [0u8; FRAME_DESC_LEN];
    let mut tokens = path
        .split(|c| matches!(c, b',' | b' ' | b'\t' | b'\n' | b'\r' | 0))
        .filter(|t| !t.is_empty());

    d[desc::PEER..desc::PEER + callsign::CALL_LEN].copy_from_slice(&match tokens.next() {
        Some(peer) => callsign::encode_bytes(peer),
        None => [b' '; callsign::CALL_LEN],
    });
    d[desc::OWN..desc::OWN + callsign::CALL_LEN].copy_from_slice(&callsign::encode_bytes(own));

    // Up to 8 via-elements, the "via" keyword skipped.
    let mut fields: Vec<&[u8]> = tokens
        .filter(|t| {
            let e = callsign::encode_bytes(t);
            !(e.starts_with(b"V ") || e.starts_with(b"VIA "))
        })
        .take(desc::MAX_DIGIS)
        .collect();

    // A leading 1–2-digit number < 16 is the port, not a digipeater.
    if let Some(first) = fields.first() {
        if (1..=2).contains(&first.len()) && first.iter().all(u8::is_ascii_digit) {
            let n = first.iter().fold(0u8, |n, c| n * 10 + (c - b'0'));
            if n < 16 {
                d[desc::PORT] = n;
                fields.remove(0);
            }
        }
    }

    for (i, digi) in fields.iter().enumerate() {
        let off = desc::DIGIS + i * callsign::CALL_LEN;
        d[off..off + callsign::CALL_LEN].copy_from_slice(&callsign::encode_bytes(digi));
    }
    d[desc::DIGI_COUNT] = fields.len() as u8;
    d[desc::DIGI_INDEX] = 0;
    d[desc::MODE] = 1;
    d
}

/// What the kernel's on-air builder makes of a descriptor ([`on_air_frame`]).
#[derive(Debug, PartialEq)]
pub enum TxBuild {
    /// The frame to send (no FCS).
    Frame(Vec<u8>),
    /// The builder returns 1 without building anything: port > 16, more than
    /// 8 digis, or a `+0x13` type outside 1..10.
    Ignored,
    /// Over the 375-byte limit: the builder returns 0.
    TooLong,
}

/// The on-air frame for a FRAME descriptor + payload, as the original kernel
/// sends it for `l2_tx_frame` (0x15):
/// * addresses: `+0x00` destination, `+0x07` source, then the `+0x0e` digis
///   from `+0x28`; digi `i` gets the H-bit when `i < +0x0f`; the last address
///   gets the extension bit. SSID octets carry the reserved bits `0x60`
///   (_inferred_: DAMA clears `0x20`). DAMA ports are not modelled.
/// * C-bits: none when `+0x11 == 0` (v1); else `+0x14 != 0` sets the
///   destination's (command), `+0x14 == 0` the source's (response).
/// * control: the type `+0x13` (1 I .. 10 UI) picks the AX.25 control byte
///   (`00 01 05 09 2f 43 0f 63 87 03`); I frames add
///   `N(S) << 1` (`+0x17`), I and S frames `N(R) << 5` (`+0x16`); `+0x15 != 0`
///   sets P/F (`0x10`).
/// * the PID `+0x12` follows the control byte for I and UI frames;
/// * then the `+0x1e` payload bytes; `15 + 7n (+1 PID) + len > 0x177` is
///   refused.
///
/// Not modelled: address mode 2 (FlexNet compressed links, never used for
/// `l2_tx_frame`).
pub fn on_air_frame(d: &[u8], payload: &[u8]) -> TxBuild {
    const CONTROL: [u8; 10] = [0x00, 0x01, 0x05, 0x09, 0x2f, 0x43, 0x0f, 0x63, 0x87, 0x03];
    if d.len() < FRAME_DESC_LEN || d[desc::PORT] > 0x10 || d[desc::DIGI_COUNT] > 8 {
        return TxBuild::Ignored;
    }
    let ty = d[desc::FRAME_TYPE];
    if !(1..=10).contains(&ty) {
        return TxBuild::Ignored;
    }
    let n = d[desc::DIGI_COUNT] as usize;
    let addr = |c: &[u8]| -> [u8; 7] {
        let mut a = [0u8; 7];
        for k in 0..6 {
            a[k] = c[k] << 1;
        }
        a[6] = 0x60 | ((c[6] & 0x0F) << 1);
        a
    };
    let mut f = Vec::with_capacity(16 + 7 * n + payload.len());
    let mut dest = addr(&d[desc::PEER..desc::PEER + 7]);
    let mut src = addr(&d[desc::OWN..desc::OWN + 7]);
    if d[mon::ADDR_MODE] != 0 {
        if d[mon::COMMAND] != 0 {
            dest[6] |= 0x80;
        } else {
            src[6] |= 0x80;
        }
    }
    f.extend_from_slice(&dest);
    f.extend_from_slice(&src);
    for i in 0..n {
        let off = desc::DIGIS + i * callsign::CALL_LEN;
        let mut a = addr(&d[off..off + 7]);
        if i < d[desc::DIGI_INDEX] as usize {
            a[6] |= 0x80;
        }
        f.extend_from_slice(&a);
    }
    *f.last_mut().expect("at least two addresses") |= 0x01;
    let mut ctl = CONTROL[(ty - 1) as usize];
    if ctl & 0x02 == 0 {
        if ctl == 0 {
            ctl = d[mon::NS].wrapping_mul(2);
        }
        ctl = ctl.wrapping_add(d[mon::NR].wrapping_mul(0x20));
    }
    if d[mon::PF] != 0 {
        ctl |= 0x10;
    }
    f.push(ctl);
    let mut header = 15 + 7 * n;
    if ty == frame_type::I || ty == frame_type::UI {
        f.push(d[desc::PID]);
        header += 1;
    }
    if header + payload.len() > 0x177 {
        return TxBuild::TooLong;
    }
    f.extend_from_slice(payload);
    TxBuild::Frame(f)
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

    // ---- N1: client death (the QSO poll timer, l2_bef 0x12, the idle release)

    fn releases(actions: &VecActions) -> Vec<Vec<u8>> {
        actions
            .0
            .lock()
            .unwrap()
            .iter()
            .filter(|a| a[0] == action::DISCONNECT)
            .cloned()
            .collect()
    }

    fn stat0(core: &mut BridgedCore, q: u16) -> u16 {
        core.stat(0, q)
    }

    #[test]
    fn a_consumed_frame_is_reported_once_however_it_was_split() {
        let (mut core, actions, state) = setup();
        let q = core.init_qso(&build_descriptor(b"N0PAX", b"N0NOD"), 1);
        let done = |a: &VecActions| {
            let all = a.0.lock().unwrap();
            all.iter().filter(|a| a[0] == action::RX_DONE).count()
        };
        core.bef(0x11, q);
        assert_eq!(done(&actions), 0, "nothing to consume");
        // one short frame, one of 700 bytes (three records)
        state.lock().unwrap().push_rx(q, 0xF0, b"a");
        state.lock().unwrap().push_rx(q, 0xF0, &[b'b'; 700]);
        assert!(core.get_i(q).is_some());
        assert_eq!(done(&actions), 0, "reading is not consuming");
        core.bef(0x0f, q);
        assert_eq!(done(&actions), 1);
        core.bef(0x11, q);
        core.bef(0x11, q);
        assert_eq!(done(&actions), 1, "the second frame is not finished");
        core.bef(0x11, q);
        assert_eq!(done(&actions), 2);
        assert_eq!(
            actions.0.lock().unwrap().last().unwrap(),
            &vec![action::RX_DONE, q as u8, 0]
        );
        assert!(core.get_i(q).is_none());
    }

    #[test]
    fn an_unpolled_qso_is_released_after_180_s_without_a_frame() {
        let (mut core, actions, _) = setup();
        let d = build_descriptor(b"N0PAX", b"N0NOD");
        let t0 = Instant::now();
        let q = core.init_qso(&d, 1);
        core.tick_at(t0 + Duration::from_secs(170));
        assert!(releases(&actions).is_empty(), "still within 180 s");
        assert_eq!(core.get_qnum(&d), q, "and findable");
        core.tick_at(t0 + Duration::from_secs(181));
        // DISCONNECT kind 3 = local release: the core drops the link, no DISC/DM.
        assert_eq!(
            releases(&actions),
            vec![vec![action::DISCONNECT, q as u8, 0, 3]]
        );
        assert_eq!(stat0(&mut core, q), 0, "the qsonum is free");
        assert_eq!(core.get_qnum(&d), 0);
        // Released once only.
        core.tick_at(t0 + Duration::from_secs(400));
        assert_eq!(releases(&actions).len(), 1);
    }

    #[test]
    fn l2_stat_0_is_the_keepalive_and_a_restarted_client_picks_the_qso_up() {
        let (mut core, actions, state) = setup();
        let d = build_descriptor(b"N0PAX", b"N0NOD");
        let q = core.init_qso(&d, 1);
        state.lock().unwrap().set_link_state(q, link::CONNECTED);
        // Other l2_stat selectors do not reload it.
        let t1 = Instant::now();
        core.stat(1, q);
        core.stat(9, q);
        // The client dies; 170 s later a new one finds the QSO and polls it.
        assert_eq!(core.get_qnum(&d), q);
        assert_eq!(stat0(&mut core, q), link::CONNECTED as u16);
        let t2 = Instant::now();
        core.tick_at(t2 + Duration::from_secs(179));
        assert!(releases(&actions).is_empty());
        core.tick_at(t1.max(t2) + Duration::from_secs(181));
        assert_eq!(releases(&actions).len(), 1);
    }

    #[test]
    fn l2_bef_0x12_sets_the_long_release_timer() {
        let (mut core, actions, state) = setup();
        let q = core.init_qso(&build_descriptor(b"N0PAX", b"N0NOD"), 1);
        // Connected, as in the measurement (an idle state-0/1 QSO would go after
        // 30 min by the idle rule first).
        state.lock().unwrap().set_link_state(q, link::CONNECTED);
        let mut req = vec![0x12];
        req.extend_from_slice(&q.to_le_bytes());
        let t = Instant::now();
        crate::dispatch::dispatch(crate::protocol::cmd::L2_BEF, &req, &mut core);
        assert!(releases(&actions).is_empty(), "0x12 sends nothing itself");
        core.tick_at(t + Duration::from_secs(951)); // measured alive at +951 s
        assert!(releases(&actions).is_empty());
        core.tick_at(t + BEF12_TIMEOUT - Duration::from_secs(1));
        assert!(releases(&actions).is_empty());
        core.tick_at(Instant::now() + BEF12_TIMEOUT + Duration::from_secs(1));
        assert_eq!(
            releases(&actions),
            vec![vec![action::DISCONNECT, q as u8, 0, 3]]
        );
    }

    #[test]
    fn ax_exit_and_appl_watchdog_neither_close_nor_keep_a_qso_alive() {
        let (mut core, actions, _) = setup();
        let q = core.init_qso(&build_descriptor(b"N0PAX", b"N0NOD"), 1);
        let t = Instant::now();
        crate::dispatch::dispatch(crate::protocol::cmd::APPL_WATCHDOG, &[1, 0], &mut core);
        crate::dispatch::dispatch(crate::protocol::cmd::AX_EXIT, &[], &mut core);
        core.tick_at(t + Duration::from_secs(100));
        assert!(releases(&actions).is_empty(), "ax_exit closes nothing");
        assert_eq!(stat0(&mut core, q), 0, "state 0, but the QSO exists");
        core.tick_at(Instant::now() + POLL_TIMEOUT + Duration::from_secs(1));
        assert_eq!(
            releases(&actions).len(),
            1,
            "only the poll timer releases it"
        );
    }

    #[test]
    fn an_idle_disconnected_qso_is_released_after_1800_1_s_even_when_polled() {
        let mut st = State::default();
        let d = build_descriptor(b"N0PAX", b"N0NOD");
        let t0 = Instant::now();
        let q = st.init_qso(&d, t0);
        st.set_link_state(q, link::DISCONNECTED);
        st.touch(q, t0);
        // The client keeps polling (l2_stat(0) every minute), no traffic at all.
        let mut t = t0;
        while t < t0 + Duration::from_secs(1800) {
            t += Duration::from_secs(60);
            st.reload_poll(q, t, POLL_TIMEOUT);
            assert!(st.expire_qsos(t).is_empty(), "at {:?}", t - t0);
        }
        assert_eq!(
            st.expire_qsos(t0 + IDLE_RELEASE + Duration::from_millis(1)),
            vec![q]
        );
        // A connected QSO is not idle-released (its T3 traffic resets the
        // kernel's counter; the mirror does not see it).
        let q2 = st.init_qso(&build_descriptor(b"N0PAX-1", b"N0NOD"), t0);
        st.set_link_state(q2, link::CONNECTED);
        st.reload_poll(q2, t0 + Duration::from_secs(3000), POLL_TIMEOUT);
        assert!(st.expire_qsos(t0 + Duration::from_secs(3100)).is_empty());
    }

    #[test]
    fn traffic_resets_the_idle_counter() {
        let mut st = State::default();
        let t0 = Instant::now();
        let q = st.init_qso(&build_descriptor(b"N0PAX", b"N0NOD"), t0);
        st.reload_poll(q, t0 + Duration::from_secs(2000), POLL_TIMEOUT);
        st.touch(q, t0 + Duration::from_secs(1000));
        assert!(st.expire_qsos(t0 + Duration::from_secs(2000)).is_empty());
        assert_eq!(
            st.expire_qsos(t0 + Duration::from_secs(1000) + IDLE_RELEASE + Duration::from_secs(1)),
            vec![q]
        );
    }

    #[test]
    fn init_qso_sets_up_the_qso_and_bef_1_connects_with_the_own_call() {
        let (mut core, actions, _) = setup();
        let desc = build_descriptor(b"N0PAX-3", b"DB0ABC"); // port 0, +0x11 = 1
        let q = core.init_qso(&desc, 1);
        assert_eq!(q, 1);
        assert!(
            actions.0.lock().unwrap().is_empty(),
            "init_qso sends nothing"
        );
        assert_eq!(core.stat(0, q), 0, "link state 0 until l2_bef(1)");
        assert_eq!(core.init_qso(&desc, 1), 1, "the same addresses: reused");
        core.bef(1, q);
        core.bef(1, q); // no second CONNECT
        let sent = actions.0.lock().unwrap();
        // CONNECT = {qso u16 LE, port, mode, desc+0x11, own NUL, path}
        assert_eq!(
            *sent,
            vec![[
                &[action::CONNECT, 1, 0, 0, 1, 1],
                b"N0PAX-3\0DB0ABC".as_ref()
            ]
            .concat()]
        );
        drop(sent);
        assert_eq!(core.stat(0, q), link::CONNECTING as u16, "2 = SABM out");
        // connecting: a new init_qso for the same addresses gets a new QSO
        assert_eq!(core.init_qso(&desc, 1), 2);
    }

    #[test]
    fn init_qso_carries_the_frame_descriptor_port_and_refuses_bad_ones() {
        let (mut core, actions, _) = setup();
        let mut desc = build_descriptor(b"N0PAX", b"DB0ABC");
        desc[desc::PORT] = 2; // app selected port 2 (Paxon sets desc[0x10] itself)
        let q = core.init_qso(&desc, 1);
        core.bef(1, q);
        assert_eq!(
            actions.0.lock().unwrap()[0],
            [&[action::CONNECT, 1, 0, 2, 1, 1], b"N0PAX\0DB0ABC".as_ref()].concat()
        );
        // port > 16, +0x0f > +0x0e -> 0; descriptor mode 0 -> released, 0
        let mut bad = desc;
        bad[desc::PORT] = 17;
        assert_eq!(core.init_qso(&bad, 1), 0);
        let mut bad = desc;
        bad[desc::DIGI_INDEX] = 1;
        assert_eq!(core.init_qso(&bad, 1), 0);
        let mut m0 = build_descriptor(b"N0PAX", b"DB0XYZ");
        m0[desc::MODE] = 0;
        assert_eq!(core.init_qso(&m0, 1), 0);
        m0[desc::MODE] = 1;
        assert_eq!(core.get_qnum(&m0), 0, "the released QSO is torn down");
    }

    #[test]
    fn descriptor_round_trips_target_ssid_and_digis() {
        let d = build_descriptor(b"N0PAX", b"DB0PR-5 DIGI1 DIGI2");
        assert_eq!(
            &d[0x00..0x07],
            &callsign::encode("DB0PR-5"),
            "peer at +0x00"
        );
        assert_eq!(d[0x0e], 2, "digi count at +0x0e");
        assert_eq!(
            &d[0x28..0x2f],
            &callsign::encode("DIGI1"),
            "first digi at +0x28"
        );
        assert_eq!(decode_path(&d), "DB0PR-5 DIGI1 DIGI2");
    }

    // ---- build_frame (0x14): expected descriptors. They are DERIVED from the
    // original FLEXCTL's token rules, not captured from a live FLEXCTL; they
    // are the spec until a capture exists.

    /// The expected descriptor: all zero except the given (offset, bytes).
    fn expect(fields: &[(usize, &[u8])]) -> [u8; FRAME_DESC_LEN] {
        let mut d = [0u8; FRAME_DESC_LEN];
        for (off, b) in fields {
            d[*off..*off + b.len()].copy_from_slice(b);
        }
        d
    }

    #[test]
    fn build_frame_vector_1_own_call_and_peer() {
        // "N0PAX-3\0N0NOD\0" — Paxon's request for SSID 3 toward N0NOD.
        let want = expect(&[
            (0x00, b"N0NOD \x30"), // peer, SSID 0
            (0x07, b"N0PAX \x33"), // own, SSID 3
            (0x11, &[1]),
        ]);
        assert_eq!(build_descriptor(b"N0PAX-3", b"N0NOD"), want);
    }

    #[test]
    fn build_frame_vector_2_via_keyword_and_digi() {
        // "N0PAX\0N0NOD via DB0ABC-1\0"
        let want = expect(&[
            (0x00, b"N0NOD \x30"),
            (0x07, b"N0PAX \x30"),
            (0x0e, &[1]),
            (0x11, &[1]),
            (0x28, b"DB0ABC\x31"),
        ]);
        assert_eq!(build_descriptor(b"N0PAX", b"N0NOD via DB0ABC-1"), want);
    }

    #[test]
    fn build_frame_vector_3_port_from_first_via_element() {
        // "N0PAX\0N0NOD 2\0" — FLEXCTL leaves the consumed "2     0" at +0x28
        // (dead, count 0); we zero it, per the spec's "rest 0".
        let want = expect(&[
            (0x00, b"N0NOD \x30"),
            (0x07, b"N0PAX \x30"),
            (0x10, &[2]),
            (0x11, &[1]),
        ]);
        assert_eq!(build_descriptor(b"N0PAX", b"N0NOD 2"), want);
    }

    #[test]
    fn build_frame_token_edge_cases() {
        // empty s2: peer stays 7 x 0x20
        assert_eq!(&build_descriptor(b"N0PAX", b"")[0x00..0x07], b"       ");
        // "V" keyword, comma separators, a number >= 16 is a digi, max 8 digis
        let d = build_descriptor(b"N0PAX", b"N0NOD V A1,A2 A3 A4 A5 A6 A7 A8 A9");
        assert_eq!(d[0x0e], 8, "at most 8 digis");
        assert_eq!(&d[0x28..0x2f], b"A1    \x30");
        let d = build_descriptor(b"N0PAX", b"N0NOD 16");
        assert_eq!((d[0x10], d[0x0e]), (0, 1), "16 is not a port");
        let d = build_descriptor(b"N0PAX", b"N0NOD VIAX");
        assert_eq!(d[0x0e], 1, "VIAX is a callsign, not the via keyword");
    }

    #[test]
    fn dispatch_build_frame_reads_both_request_strings() {
        // The whole path through the dispatcher: the mailbox request bytes.
        let (mut core, _, _) = setup();
        let r = crate::dispatch::dispatch(
            crate::protocol::cmd::BUILD_FRAME,
            b"N0PAX-3\0N0NOD\0",
            &mut core,
        );
        assert_eq!(r.status, crate::protocol::STATUS_OK);
        assert_eq!(r.data, build_descriptor(b"N0PAX-3", b"N0NOD").to_vec());
        // Paxon's own-call check compares strcall(desc+0x00) with MyCall.
        assert_ne!(&r.data[0x00..0x07], &r.data[0x07..0x0e], "peer != own");
    }

    #[test]
    fn set_pid_resp_dm_and_chused_reach_the_core() {
        let (mut core, actions, state) = setup();
        core.set_pid(4, 0xCC);
        let mut d = build_descriptor(b"N0PAX-3", b"N0NOD via DB0ABC");
        d[desc::PORT] = 1;
        core.resp_dm(&d);
        {
            let sent = actions.0.lock().unwrap();
            assert_eq!(sent[0], vec![action::SET_PID, 4, 0, 0xCC]);
            assert_eq!(
                sent[1],
                [&[action::RESP_DM, 1], b"N0PAX-3\0N0NOD DB0ABC".as_ref()].concat()
            );
        }
        assert_eq!(core.chused(0), 0, "unknown channel");
        // a driver is bound once the core reports the channel's state; the loop
        // channel 15 is always in use
        apply_push(&[push::CH_STATE, 0, 0x08], &state);
        assert_eq!(
            (core.chused(0), core.chused(15), core.chused(16)),
            (1, 1, 0)
        );
    }

    #[test]
    fn a_long_received_i_frame_is_split_into_300_byte_records() {
        // X1: 364 info bytes used to arrive as 316 (the rest cut silently)
        let (mut core, _, state) = setup();
        let data: Vec<u8> = (0..364u32).map(|i| i as u8).collect();
        let mut body = vec![push::RX, 3, 0, 0xF0];
        body.extend_from_slice(&data);
        apply_push(&body, &state);
        let first = core.get_i(3).unwrap();
        core.bef(0x0f, 3);
        let second = core.get_i(3).unwrap();
        assert_eq!((first.1.len(), second.1.len()), (300, 64));
        assert_eq!([first.1, second.1].concat(), data, "nothing lost, in order");
        assert_eq!(second.0, 0xF0);
        let rec = crate::dispatch::i_record(Some((0xF0, vec![0; 300])));
        assert!(
            rec.len() <= crate::dispatch::REC_GET_I_LEN,
            "fits the 320 bytes the client reads"
        );
    }

    #[test]
    fn get_tic_counts_up_in_100ms_units() {
        let (mut core, _, _) = setup();
        core.started -= std::time::Duration::from_millis(1234);
        assert!((12..=13).contains(&core.get_tic()));
    }

    #[test]
    fn tx_frame_builds_the_frame_the_descriptor_describes() {
        // what l2_send_ui sets: +0x11 = 1, +0x12 = PID, +0x13 = 10, +0x14 = 1
        let ui_desc = |own: &[u8], path: &[u8], pid| {
            let mut d = build_descriptor(own, path);
            d[0x11] = 1;
            d[0x12] = pid;
            d[0x13] = frame_type::UI;
            d[0x14] = 1;
            d
        };
        let (mut core, actions, _) = setup();
        let mut d = ui_desc(b"N0PAX-3", b"APRS via DIGI", 0xCC);
        d[desc::PORT] = 1;
        assert!(core.tx_frame(&d, b"x"));
        let sent = actions.0.lock().unwrap().clone();
        let mut want = vec![action::TX_RAW, 1];
        want.extend_from_slice(&ax25_ui(&["APRS", "N0PAX-3", "DIGI"], 0xCC, b"x"));
        want[2 + 6] |= 0x80; // command: dest C-bit
        assert_eq!(sent, vec![want], "UI, own call from +0x07, PID from +0x12");

        // I frame N(S) 2, N(R) 5, P, response (src C-bit), PID F0
        let mut d = build_descriptor(b"DB0ME", b"DB0PR");
        (
            d[0x11], d[0x12], d[0x13], d[0x14], d[0x15], d[0x16], d[0x17],
        ) = (1, 0xF0, frame_type::I, 0, 1, 5, 2);
        let TxBuild::Frame(f) = on_air_frame(&d, b"hi") else {
            panic!()
        };
        assert_eq!((f[6] & 0x80, f[13] & 0x80), (0, 0x80), "response");
        assert_eq!(
            (f[13] & 1, f[14], f[15], &f[16..]),
            (1, 0xB4, 0xF0, &b"hi"[..])
        );

        // v1 SABM (no C-bits), P; a digi already repeated (+0x0f = 1)
        let mut d = build_descriptor(b"DB0ME", b"DB0PR D1 D2");
        (d[0x0f], d[0x11], d[0x13], d[0x15]) = (1, 0, frame_type::SABM, 1);
        let TxBuild::Frame(f) = on_air_frame(&d, b"") else {
            panic!()
        };
        assert_eq!((f[6] & 0x80, f[13] & 0x80), (0, 0), "v1");
        assert_eq!(
            (f[20] & 0x80, f[27] & 0x81),
            (0x80, 0x01),
            "H on D1; D2 last"
        );
        assert_eq!((f[28], f.len()), (0x3F, 29), "SABM|P, no PID");

        // RR N(R) 3; type 0 and port 17 are ignored (1, nothing sent); too long
        d[0x0f] = 0;
        (d[0x13], d[0x15], d[0x16]) = (frame_type::RR, 0, 3);
        let TxBuild::Frame(f) = on_air_frame(&d, b"") else {
            panic!()
        };
        assert_eq!(f[28], 0x61);
        d[0x13] = 0;
        assert_eq!(on_air_frame(&d, b""), TxBuild::Ignored);
        let mut d = ui_desc(b"N0PAX", b"CQ", 0xF0);
        d[desc::PORT] = 17;
        assert_eq!(on_air_frame(&d, b""), TxBuild::Ignored);
        d[desc::PORT] = 0;
        assert!(matches!(on_air_frame(&d, &[0; 359]), TxBuild::Frame(_)));
        assert_eq!(on_air_frame(&d, &[0; 360]), TxBuild::TooLong);
        d[0x13] = frame_type::DISC;
        assert!(
            matches!(on_air_frame(&d, &[0; 360]), TxBuild::Frame(_)),
            "no PID byte"
        );
    }

    // ---- l2_bef (0x19): disconnect / abort ("Gap resolutions" func table)

    #[test]
    fn bef_funcs_3_to_6_reach_the_core_as_disconnect_kinds() {
        let (mut core, actions, _) = setup();
        // through the dispatcher: {u8 func@0; u16 val@1} = qso 7
        let bef = |core: &mut BridgedCore, func: u8| {
            let mut req = vec![func];
            req.extend_from_slice(&7u16.to_le_bytes());
            crate::dispatch::dispatch(crate::protocol::cmd::L2_BEF, &req, core)
        };
        for func in [3u8, 4, 5, 6] {
            bef(&mut core, func);
        }
        for func in [1u8, 2, 7] {
            bef(&mut core, func); // connect (sent with CONNECT), accept (none pending), enqueue
        }
        let sent = actions.0.lock().unwrap();
        assert_eq!(
            *sent,
            vec![
                vec![action::DISCONNECT, 7, 0, 1], // 3: DM
                vec![action::DISCONNECT, 7, 0, 0], // 4: DISC after the data is acked
                vec![action::DISCONNECT, 7, 0, 2], // 5: discard the data, DISC
                vec![action::DISCONNECT, 7, 0, 3], // 6: local release, no frame
            ]
        );
    }

    // ---- l2_stat / l2_get_qnum / l2_get_f after l2_init_qso (M3, M4)

    #[test]
    fn the_link_state_follows_the_core_after_bef_1() {
        let (mut core, _, state) = setup();
        let q = core.init_qso(&build_descriptor(b"N0PAX-3", b"N0NOD"), 1);
        core.bef(1, q);
        assert_eq!(core.stat(0, q), link::CONNECTING as u16, "2 = SABM out");
        state.lock().unwrap().set_link_state(q, link::CONNECTED);
        assert_eq!(core.stat(0, q), 5);
        state.lock().unwrap().push_rx(q, 0xF0, b"x");
        assert_eq!(core.stat(0, q), 5 | 0x40, "data queued");
    }

    #[test]
    fn l2_stat_selectors_for_qsos_and_channels() {
        let (mut core, _, state) = setup();
        let q = core.init_qso(&build_descriptor(b"DB0ME", b"DB0PR"), 1);
        assert_eq!(
            core.stat(10, q),
            0,
            "0 = may send (measured; ipax polls it)"
        );
        assert_eq!((core.stat(0, 99), core.stat(10, 99)), (0, 0), "no such QSO");
        assert_eq!(core.stat(1, q), 0, "no TX backlog");
        assert_eq!(core.stat(2, q), 2);
        state.lock().unwrap().push_rx(q, 0xF0, b"abc");
        state.lock().unwrap().push_rx(q, 0xF0, b"de");
        assert_eq!(
            (core.stat(6, q), core.stat(9, q)),
            (3, 2),
            "first RX length, count"
        );
        assert_eq!(
            (core.stat(0x20, 0), core.stat(0x27, 1)),
            (1, 0),
            "QSOs per channel"
        );
        core.bef(6, q);
        assert_eq!((core.stat(0, q), core.stat(0x20, 0)), (0, 0), "torn down");
        // channel selectors: 0x21 heard-list size, 0x28 ch_state & 0x70
        apply_push(&[push::CH_STATE, 1, 0x7F], &state);
        apply_push(
            &rx_frame_push(1, &ax25(&["CQ", "DB0PR"], 0, 0x03, Some(0xF0), b"")),
            &state,
        );
        apply_push(
            &rx_frame_push(1, &ax25(&["CQ", "DB0XY"], 0, 0x03, Some(0xF0), b"")),
            &state,
        );
        assert_eq!((core.stat(0x21, 1), core.stat(0x28, 1)), (2, 0x70));
        assert_eq!(core.stat(0x21, 0), 0);
        // through the dispatcher: status = the value
        let r = crate::dispatch::dispatch(crate::protocol::cmd::L2_STAT, &[0x21, 1, 0], &mut core);
        assert_eq!((r.status, &r.data[..2]), (2, &[2u8, 0][..]));
    }

    #[test]
    fn get_qnum_matches_port_digis_and_calls_in_any_state() {
        let (mut core, _, state) = setup();
        let d3 = build_descriptor(b"N0PAX-3", b"N0NOD via D1");
        assert_eq!(core.get_qnum(&d3), 0, "no QSO yet");
        let q = core.init_qso(&d3, 1);
        assert_eq!(core.get_qnum(&d3), q, "state 0 matches");
        // every compared field: own SSID, peer, digi, digi count, +0x0f, port
        for other in [
            build_descriptor(b"N0PAX-4", b"N0NOD via D1"),
            build_descriptor(b"N0PAX-3", b"N0XYZ via D1"),
            build_descriptor(b"N0PAX-3", b"N0NOD via D2"),
            build_descriptor(b"N0PAX-3", b"N0NOD"),
            {
                let mut d = d3;
                d[desc::DIGI_INDEX] = 1;
                d
            },
            {
                let mut d = d3;
                d[desc::PORT] = 1;
                d
            },
        ] {
            assert_eq!(core.get_qnum(&other), 0);
        }
        // disconnected still matches (Paxon: "Bestehendes QSO gefunden")
        state.lock().unwrap().set_link_state(q, link::DISCONNECTED);
        assert_eq!(core.get_qnum(&d3), q);
        // released (l2_bef 6) -> torn down, gone
        core.bef(6, q);
        assert_eq!(core.get_qnum(&d3), 0);
    }

    #[test]
    fn get_f_returns_the_descriptor_the_qso_was_opened_with() {
        let (mut core, _, _) = setup();
        let d = build_descriptor(b"N0PAX-3", b"N0NOD via DB0ABC-1");
        let q = core.init_qso(&d, 1);
        assert_eq!(core.get_f(q), Some(d));
        assert_eq!(core.get_f(99), None, "unknown QSO");
        let r = crate::dispatch::dispatch(crate::protocol::cmd::L2_GET_F, &[99, 0], &mut core);
        assert_eq!(
            (r.status, r.data),
            (0, vec![0; 4]),
            "status 0 (+ its dword): no such QSO"
        );
    }

    #[test]
    fn get_ident_serves_the_pushed_text_nul_terminated() {
        let (mut core, _, state) = setup();
        apply_push(b"\x85\x01KISS 127.0.0.1:8001\0", &state);
        let rec = core.get_ident(1);
        assert_eq!(&rec[..20], b"KISS 127.0.0.1:8001\0");
        assert_eq!(
            core.get_ident(7),
            [0u8; 20],
            "unknown channel: empty string"
        );
        // longer than 19 characters: cut, still NUL-terminated
        apply_push(b"\x85\x02ABCDEFGHIJKLMNOPQRSTUVWXYZ\0", &state);
        assert_eq!(&core.get_ident(2)[..], b"ABCDEFGHIJKLMNOPQRS\0");
    }

    #[test]
    fn reads_are_served_from_the_mirror_without_actions() {
        let (mut core, actions, state) = setup();
        // core pushes: RX for qso 5, and channel 0 state = 3
        apply_push(&[push::RX, 5, 0, 0xF0, b'h', b'i'], &state);
        apply_push(&[push::CH_STATE, 0, 3], &state);
        assert_eq!(core.get_i(5), Some((0xF0, b"hi".to_vec())));
        assert_eq!(
            core.get_i(5),
            Some((0xF0, b"hi".to_vec())),
            "peeked, not dequeued"
        );
        assert_eq!(core.ch_state(0), 3);
        assert_eq!(core.ch_active(0), 1);
        // none of those reads emitted an action across the pipe
        assert!(actions.0.lock().unwrap().is_empty());
        core.bef(0x0f, 5); // the app consumes it: the core is told
        assert_eq!(core.get_i(5), None);
        assert_eq!(
            *actions.0.lock().unwrap(),
            vec![vec![action::RX_DONE, 5, 0]]
        );
    }

    #[derive(Default)]
    struct CountNotify {
        monitor: std::cell::Cell<u32>,
        routes: std::cell::Cell<u32>,
        qso_data: std::cell::Cell<u32>,
        qso_state: std::cell::Cell<u32>,
        channel_state: std::cell::Cell<u32>,
        unproto: std::cell::Cell<u32>,
        connect_request: std::cell::Cell<u32>,
    }
    impl Notify for CountNotify {
        fn on_connect_request(&self) {
            self.connect_request.set(self.connect_request.get() + 1);
        }
        fn on_unproto(&self) {
            self.unproto.set(self.unproto.get() + 1);
        }
        fn on_monitor(&self) {
            self.monitor.set(self.monitor.get() + 1);
        }
        fn on_routes(&self, _state: &State) {
            self.routes.set(self.routes.get() + 1);
        }
        fn on_qso_data(&self) {
            self.qso_data.set(self.qso_data.get() + 1);
        }
        fn on_qso_state(&self) {
            self.qso_state.set(self.qso_state.get() + 1);
        }
        fn on_channel_state(&self) {
            self.channel_state.set(self.channel_state.get() + 1);
        }
    }

    #[test]
    fn pushes_pulse_the_matching_kernel_events() {
        let (mut core, _actions, state) = setup();
        let notify = CountNotify::default();
        let mut stream = frame(&[push::CH_STATE, 0, 1]); // port 0 up
        stream.extend(frame(&[push::CH_STATE, 0, 1])); // unchanged: no pulse
        stream.extend(frame(&[push::LINK_STATE, 3, 0, link::CONNECTING]));
        stream.extend(frame(&[push::LINK_STATE, 3, 0, link::CONNECTED]));
        stream.extend(frame(&[push::LINK_STATE, 3, 0, link::CONNECTED])); // unchanged
        stream.extend(frame(&[push::RX, 3, 0, 0xF0, b'h', b'i']));
        stream.extend(frame(&[push::RX, 3, 0, 0xF0])); // empty: nothing to read
        run_reader(Cursor::new(stream), state, &notify);

        assert_eq!(notify.channel_state.get(), 1, "Channel State: on a change");
        assert_eq!(notify.qso_state.get(), 2, "QSO State Change: 2 and 5");
        assert_eq!(notify.qso_data.get(), 1, "QSO Data: per delivered data");
        assert_eq!(core.stat(0, 3), (link::CONNECTED | 0x40) as u16);
        assert_eq!(core.get_i(3), Some((0xF0, b"hi".to_vec())));
    }

    #[test]
    fn the_server_creates_the_six_events_paxon_opens() {
        // Names as Paxon 2.0.0.1114 opens them (strings at 0x5326dc..0x532754).
        assert_eq!(
            events::ALL,
            [
                "FlexNet QSO Data",
                "FlexNet QSO State Change",
                "FlexNet Connect Request",
                "FlexNet Unproto Received",
                "FlexNet Channel State",
                "FlexNet Node Frame",
            ]
        );
    }

    #[test]
    fn reader_folds_framed_pushes_into_state() {
        let (mut core, _actions, state) = setup();
        let mut stream = frame(&[push::RX, 7, 0, 0xF0, b'a']);
        stream.extend(frame(&[push::RX, 7, 0, 0xF0, b'b']));
        stream.extend(frame(&[push::LINK_STATE, 7, 0, 1]));
        run_reader(Cursor::new(stream), state, &NoNotify);
        // l2_get_i returns the oldest until l2_bef(0x0f) (or 0x11) consumes it
        assert_eq!(core.get_i(7), Some((0xF0, b"a".to_vec())));
        assert_eq!(core.get_i(7), Some((0xF0, b"a".to_vec())));
        core.bef(0x0f, 7);
        assert_eq!(core.get_i(7), Some((0xF0, b"b".to_vec())));
        core.bef(0x11, 7);
        assert_eq!(core.get_i(7), None);
    }

    #[test]
    fn monitor_push_notifies_and_buffers() {
        let (mut core, _actions, state) = setup();
        let notify = CountNotify::default();
        core.set_caller(77);
        assert!(core.set_monitor(&[0xFF, 0xFF, 0, 3, 0]));
        let raw = ax25_ui(&["APRS", "DB0ABC-1"], 0xF0, b"fr");
        let mut body = vec![push::MONITOR, 2, 0];
        body.extend_from_slice(&raw);
        let mut stream = frame(&body);
        stream.extend(frame(&[push::MONITOR, 2, 0, 0x01])); // garbage: dropped

        run_reader(Cursor::new(stream), state.clone(), &notify);

        assert_eq!(notify.monitor.get(), 1, "notifier fired once for the frame");
        assert_eq!(core.get_monitor(), trace_record(2, 0, &raw).unwrap());
        assert!(core.get_monitor().is_empty(), "dequeued");
        assert!(
            core.chk_monitor(),
            "chk = the slot still exists, not data waiting"
        );
    }

    /// An on-air AX.25 UI frame: addresses (dest, src, digis), 0x03, PID, info.
    fn ax25_ui(calls: &[&str], pid: u8, info: &[u8]) -> Vec<u8> {
        let mut v = Vec::new();
        for (n, c) in calls.iter().enumerate() {
            let (base, ssid) = c.split_once('-').unwrap_or((c, "0"));
            let mut a = [b' ' << 1; 7];
            for (k, ch) in base.bytes().enumerate() {
                a[k] = ch << 1;
            }
            a[6] = 0x60 | (ssid.parse::<u8>().unwrap() << 1) | (n == calls.len() - 1) as u8;
            v.extend_from_slice(&a);
        }
        v.push(0x03);
        v.push(pid);
        v.extend_from_slice(info);
        v
    }

    /// An on-air frame: addresses (dest, src, digis; the first `h` digis with the
    /// H-bit set), the control byte, then (I/UI) the PID and info.
    fn ax25(calls: &[&str], h: usize, control: u8, pid: Option<u8>, info: &[u8]) -> Vec<u8> {
        let mut v = ax25_ui(calls, 0, b"");
        v.truncate(calls.len() * 7);
        for k in 0..h {
            v[(2 + k) * 7 + 6] |= 0x80;
        }
        v.push(control);
        v.extend(pid);
        v.extend_from_slice(info);
        v
    }

    fn rx_frame_push(port: u8, raw: &[u8]) -> Vec<u8> {
        [&[push::RX_FRAME, port], raw].concat()
    }

    // ---- l2_get_ui (0x07): listen slots + the RX descriptor record

    #[test]
    fn ui_record_is_the_rx_descriptor_plus_payload_at_0x60() {
        // UI CQ <- DB0PR-1 via DIGI1* (repeated), PID F0, "hello", port 2
        let raw = ax25(&["CQ", "DB0PR-1", "DIGI1"], 1, 0x03, Some(0xF0), b"hello");
        let rec = ui_record(2, &parse_rx(&raw).unwrap());
        assert_eq!(rec.len(), 0x18C, "what the client reads");
        assert_eq!(&rec[0x00..0x07], b"CQ    \x30", "+0x00 = destination (RX)");
        assert_eq!(&rec[0x07..0x0e], b"DB0PR \x31", "+0x07 = source (RX)");
        assert_eq!(
            (rec[0x0e], rec[0x0f], rec[0x10]),
            (1, 1, 2),
            "digis, repeated, port"
        );
        assert_eq!((rec[0x12], rec[0x13]), (0xF0, 10), "PID, type 10 = UI");
        assert_eq!(&rec[0x1e..0x20], &5u16.to_le_bytes(), "payload length");
        assert_eq!(
            &rec[0x20..0x24],
            &[0; 4],
            "no server pointer; the client sets it"
        );
        assert_eq!(&rec[0x28..0x2f], b"DIGI1 \x30");
        assert_eq!(&rec[0x60..0x65], b"hello", "payload at +0x60");
        assert!(rec[0x65..].iter().all(|&b| b == 0));
    }

    #[test]
    fn parse_rx_classifies_and_counts_repeated_digis() {
        let raw = ax25(&["A", "B", "D1", "D2"], 1, 0x3F, None, b"");
        let sabm = parse_rx(&raw).unwrap();
        assert_eq!(
            (sabm.frame_type, sabm.digis.len(), sabm.repeated),
            (frame_type::SABM, 2, 1)
        );
        let raw = ax25(&["A", "B"], 0, 0x22, Some(0xF0), b"x");
        let i = parse_rx(&raw).unwrap();
        assert_eq!(
            (i.frame_type, i.pid, i.payload),
            (frame_type::I, Some(0xF0), &b"x"[..])
        );
        for (ctrl, t) in [
            (0x41, frame_type::RR),
            (0x05, frame_type::RNR),
            (0x09, frame_type::REJ),
            (0x53, frame_type::DISC),
            (0x1F, frame_type::DM),
            (0x73, frame_type::UA),
            (0x87, frame_type::FRMR),
            (0x6F, 0), // SABME: not in the table
        ] {
            assert_eq!(classify(ctrl), t, "control {ctrl:#04x}");
        }
        let nine = ["A", "B", "1", "2", "3", "4", "5", "6", "7", "8", "9"];
        assert!(
            parse_rx(&ax25(&nine, 0, 0x03, Some(0xF0), b"")).is_none(),
            "> 8 digis"
        );
    }

    #[test]
    fn get_ui_listens_then_hands_out_one_frame_per_call() {
        let (mut core, actions, state) = setup();
        let notify = CountNotify::default();
        let ui = |dest: &str, info: &[u8]| {
            rx_frame_push(0, &ax25(&[dest, "DB0PR"], 0, 0x03, Some(0xF0), info))
        };
        // Not listening yet: the frame is not kept.
        run_reader(
            Cursor::new(frame(&ui("CQ", b"early"))),
            state.clone(),
            &notify,
        );
        assert_eq!(notify.unproto.get(), 0);

        // The first poll registers the slot (and finds nothing).
        let r = crate::dispatch::dispatch(crate::protocol::cmd::L2_GET_UI, b"CQ\0", &mut core);
        assert_eq!(
            (r.status, r.data),
            (crate::protocol::STATUS_FAIL, vec![0; 4])
        );

        let mut stream = frame(&ui("CQ", b"one"));
        stream.extend(frame(&ui("CQ", b"two")));
        stream.extend(frame(&ui("QST", b"other call"))); // nobody listens
        run_reader(Cursor::new(stream), state.clone(), &notify);
        assert_eq!(notify.unproto.get(), 2, "Unproto Received per queued frame");

        for want in [&b"one"[..], b"two"] {
            let r = crate::dispatch::dispatch(crate::protocol::cmd::L2_GET_UI, b"CQ\0", &mut core);
            assert_eq!(r.status, crate::protocol::STATUS_OK);
            assert_eq!(&r.data[0x60..0x60 + want.len()], want);
        }
        assert!(core.get_ui(b"CQ").is_none(), "drained");
        assert!(
            actions.0.lock().unwrap().is_empty(),
            "served from the mirror"
        );
    }

    #[test]
    fn ui_listening_needs_the_exact_ssid_and_all_digis_repeated() {
        let (_core, _actions, state) = setup();
        let t0 = Instant::now();
        state.lock().unwrap().get_ui(b"CQ-1", t0);
        let offer = |raw: Vec<u8>| apply_push_at(&rx_frame_push(0, &raw), &state, t0);
        assert!(matches!(
            offer(ax25(&["CQ", "B"], 0, 0x03, Some(0xF0), b"")),
            PushKind::Other
        ));
        assert!(
            matches!(
                offer(ax25(&["CQ-1", "B", "D1"], 0, 0x03, Some(0xF0), b"")),
                PushKind::Other
            ),
            "not yet repeated by D1"
        );
        assert!(matches!(
            offer(ax25(&["CQ-1", "B", "D1"], 1, 0x03, Some(0xF0), b"")),
            PushKind::Unproto
        ));
        assert!(
            matches!(
                offer(ax25(&["CQ-1", "B"], 0, 0x3F, None, b"")),
                PushKind::Other
            ),
            "a SABM is not unproto"
        );
        assert!(
            matches!(
                offer(ax25(&["CQ-1", "B"], 0, 0x03, Some(0xF0), &[b'x'; 301])),
                PushKind::Other
            ),
            "> 300 info bytes: dropped by the RX parser"
        );
    }

    #[test]
    fn a_ui_slot_stops_listening_10s_after_the_last_poll() {
        let (_core, _actions, state) = setup();
        let t0 = Instant::now();
        let raw = ax25(&["CQ", "B"], 0, 0x03, Some(0xF0), b"x");
        let mut st = state.lock().unwrap();
        assert!(st.get_ui(b"CQ", t0).is_none());
        let t1 = t0 + Duration::from_secs(9);
        assert!(
            st.offer_ui(0, &parse_rx(&raw).unwrap(), t1),
            "within the window"
        );
        // queued, but no poll for > 10 s: the timer runs out, the queue is dropped
        let t2 = t0 + Duration::from_secs(11);
        assert!(!st.offer_ui(0, &parse_rx(&raw).unwrap(), t2));
        st.expire_slots(t2);
        assert!(st.slots.is_empty(), "both timers out: slot freed");
        assert!(st.get_ui(b"CQ", t2).is_none(), "the old frame is gone");
    }

    #[test]
    fn at_most_20_listen_slots() {
        let (_core, _actions, state) = setup();
        let now = Instant::now();
        let mut st = state.lock().unwrap();
        for n in 0..25 {
            st.get_ui(format!("CALL{n}").as_bytes(), now);
        }
        assert_eq!(st.slots.len(), MAX_LISTEN_SLOTS);
        assert!(
            st.get_ui(b"", now).is_none() && st.slots.len() == 20,
            "empty call ignored"
        );
    }

    // ---- l2_get_sabm (0x05) + l2_bef 2/3: incoming connects

    fn incoming_push(r: u16, port: u8, raw: &[u8]) -> Vec<u8> {
        let mut b = vec![push::INCOMING];
        b.extend_from_slice(&r.to_le_bytes());
        b.push(port);
        b.extend_from_slice(raw);
        b
    }

    #[test]
    fn reply_descriptor_swaps_the_calls_and_reverses_the_digis() {
        let raw = ax25(&["DB0ME-3", "DB0PR", "D1", "D2"], 2, 0x3F, None, b"");
        let rx = rx_descriptor(1, &parse_rx(&raw).unwrap());
        assert_eq!((rx[0x0e], rx[0x0f], rx[0x13]), (2, 2, frame_type::SABM));
        let d = reply_descriptor(&rx);
        assert_eq!(&d[0x00..0x07], b"DB0PR \x30", "+0x00 = the peer");
        assert_eq!(&d[0x07..0x0e], b"DB0ME \x33", "+0x07 = our call");
        assert_eq!(
            (d[0x0e], d[0x0f], d[0x10]),
            (2, 0, 1),
            "count, none to go, port"
        );
        assert_eq!(&d[0x28..0x2f], b"D2    \x30", "digis in reverse order");
        assert_eq!(&d[0x2f..0x36], b"D1    \x30");
        assert_eq!(d[0x13], frame_type::SABM, "bytes 0x10..0x28 copied");
        let half = rx_descriptor(
            0,
            &parse_rx(&ax25(&["A", "B", "D1", "D2"], 1, 0x3F, None, b"")).unwrap(),
        );
        assert_eq!(reply_descriptor(&half)[0x0f], 1, "n - repeated");
    }

    #[test]
    fn an_incoming_connect_is_queued_dequeued_and_accepted() {
        let (mut core, actions, state) = setup();
        let notify = CountNotify::default();
        let sabm = ax25(&["DB0ME-3", "DB0PR"], 0, 0x3F, None, b"");
        let get_sabm = |core: &mut BridgedCore| {
            crate::dispatch::dispatch(crate::protocol::cmd::L2_GET_SABM, b"DB0ME-3\0", core)
        };

        // nobody listens yet: not queued
        run_reader(
            Cursor::new(frame(&incoming_push(9, 0, &sabm))),
            state.clone(),
            &notify,
        );
        assert_eq!(notify.connect_request.get(), 0);
        // the first poll registers the call; nothing pending -> status 0
        let r = get_sabm(&mut core);
        assert_eq!((r.status, r.data), (0, vec![0; 4]), "status = qso = 0");

        // the peer repeats its SABM (same ref): one Connect Request, one QSO
        let mut stream = frame(&incoming_push(9, 0, &sabm));
        stream.extend(frame(&incoming_push(9, 0, &sabm)));
        run_reader(Cursor::new(stream), state.clone(), &notify);
        assert_eq!(notify.connect_request.get(), 1);

        let r = get_sabm(&mut core);
        assert_eq!(r.status, crate::protocol::STATUS_OK);
        let qso = u16::from_le_bytes([r.data[0], r.data[1]]);
        assert_eq!(qso, 1);
        assert_eq!(
            get_sabm(&mut core).status,
            crate::protocol::STATUS_FAIL,
            "dequeued"
        );

        // what the app shows (l2_get_f) and its state before accepting
        let d = core.get_f(qso).unwrap();
        assert_eq!(callsign::decode(&d[0x00..0x07]), "DB0PR");
        assert_eq!(callsign::decode(&d[0x07..0x0e]), "DB0ME-3");
        assert_eq!(core.stat(0, qso), 0, "link state 0 until accepted");

        // l2_bef(2, qso) -> ACCEPT {qso; ref}
        crate::dispatch::dispatch(crate::protocol::cmd::L2_BEF, &[2, qso as u8, 0], &mut core);
        assert_eq!(
            *actions.0.lock().unwrap(),
            vec![vec![action::ACCEPT, 1, 0, 9, 0]]
        );
        // no longer pending: a second func 2 does nothing
        crate::dispatch::dispatch(crate::protocol::cmd::L2_BEF, &[2, qso as u8, 0], &mut core);
        assert_eq!(actions.0.lock().unwrap().len(), 1);
    }

    #[test]
    fn bef_3_refuses_a_pending_connect_4_to_6_drop_it() {
        let (mut core, actions, state) = setup();
        let now = Instant::now();
        state.lock().unwrap().get_sabm(b"DB0ME", now);
        for (r, peer) in [(1u16, "P1"), (2, "P2"), (3, "P3"), (4, "P4")] {
            let sabm = ax25(&["DB0ME", peer], 0, 0x3F, None, b"");
            apply_push_at(&incoming_push(r, 0, &sabm), &state, now);
        }
        let qsos: Vec<u16> = (0..4).map(|_| core.get_sabm(b"DB0ME")).collect();
        assert_eq!(qsos, vec![1, 2, 3, 4]);
        for (q, func) in [(1u16, 3u8), (2, 4), (3, 5), (4, 6), (4, 1)] {
            core.bef(func, q);
        }
        assert_eq!(
            *actions.0.lock().unwrap(),
            vec![
                vec![action::REFUSE, 1, 0, 1, 0],
                vec![action::DROP, 2, 0, 2, 0],
                vec![action::DROP, 3, 0, 3, 0],
                vec![action::DROP, 4, 0, 4, 0],
            ],
            "func 1 on a pending connect does nothing"
        );
    }

    #[test]
    fn a_slot_that_stops_listening_refuses_its_queued_connects() {
        let (mut core, actions, state) = setup();
        let t0 = Instant::now();
        let sabm = ax25(&["DB0ME", "DB0PR"], 0, 0x3F, None, b"");
        {
            let mut st = state.lock().unwrap();
            st.get_sabm(b"DB0ME", t0);
            let rx = parse_rx(&sabm).unwrap();
            assert!(
                st.offer_sabm(5, 0, &rx, t0 + Duration::from_secs(10)),
                "10 s: still listening"
            );
            let rx2_raw = ax25(&["DB0ME", "DB0XY"], 0, 0x3F, None, b"");
            let rx2 = parse_rx(&rx2_raw).unwrap();
            assert!(
                !st.offer_sabm(6, 0, &rx2, t0 + Duration::from_secs(11)),
                "past the window"
            );
            // and only to the call listened for, with all digis repeated
            let other_raw = ax25(&["DB0ME-1", "DB0XY"], 0, 0x3F, None, b"");
            let other = parse_rx(&other_raw).unwrap();
            assert!(!st.offer_sabm(7, 0, &other, t0));
            let via_raw = ax25(&["DB0ME", "DB0XY", "D1"], 0, 0x3F, None, b"");
            let via = parse_rx(&via_raw).unwrap();
            assert!(!st.offer_sabm(8, 0, &via, t0));
        }
        // the app never dequeued it; once the timer is out, tick refuses it
        core.tick(); // real time: t0 was "now", still within the window
        assert!(actions.0.lock().unwrap().is_empty());
        let refused = state
            .lock()
            .unwrap()
            .expire_slots(t0 + Duration::from_secs(11));
        assert_eq!(refused, vec![(1, 5)]);
        assert!(state.lock().unwrap().slots.is_empty(), "slot freed");
    }

    // ---- ax_init (0x36): non-destructive, waits for the core's port states

    #[test]
    fn ax_init_of_a_second_client_leaves_the_first_ones_state_alone() {
        let (mut core, actions, state) = setup();
        let mut stream = frame(&[push::CH_STATE, 0, 1]);
        stream.extend(frame(b"\x85\x00KISS\0"));
        stream.extend(frame(&[push::READY]));
        run_reader(Cursor::new(stream), state.clone(), &NoNotify);

        // client 1: ax_init, a QSO with data queued, a monitor slot
        core.set_caller(1);
        assert_eq!(core.ax_init(), 1);
        core.set_monitor(&[0xFF, 0xFF, 0, 3, 0]);
        let q = core.init_qso(&build_descriptor(b"DB0ME", b"DB0PR"), 1);
        state.lock().unwrap().set_link_state(q, link::CONNECTED);
        state.lock().unwrap().push_rx(q, 0xF0, b"for client 1");

        // client 2 starts
        core.set_caller(2);
        assert_eq!(core.ax_init(), 1);
        assert_eq!(core.ch_active(0), 1, "ports known");

        core.set_caller(1);
        assert_eq!(core.stat(0, q), (link::CONNECTED | 0x40) as u16);
        assert_eq!(core.get_i(q), Some((0xF0, b"for client 1".to_vec())));
        assert!(core.chk_monitor(), "client 1's monitor slot survives");
        assert_eq!(
            core.get_f(q).unwrap()[0x00..0x07],
            callsign::encode("DB0PR")
        );
        assert!(
            !actions.0.lock().unwrap().contains(&vec![action::INIT]),
            "READY was in: no INIT needed"
        );
    }

    #[test]
    fn ax_init_before_ready_asks_the_core_and_waits_for_the_ports() {
        let (mut core, actions, state) = setup();
        let feeder = {
            let state = state.clone();
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(50));
                let mut stream = frame(&[push::CH_STATE, 3, 1]);
                stream.extend(frame(&[push::READY]));
                run_reader(Cursor::new(stream), state, &NoNotify);
            })
        };
        assert_eq!(core.ax_init(), 1);
        assert_eq!(core.ch_active(3), 1, "port state in before ax_init replied");
        assert_eq!(*actions.0.lock().unwrap(), vec![vec![action::INIT]]);
        feeder.join().unwrap();

        // no core answer at all: ax_init still replies, after the bounded wait
        let (mut core, _, _) = setup();
        core.ready_wait = Duration::from_millis(20);
        assert_eq!(core.ax_init(), 1);
    }

    // ---- l2_report_mh (0x2F): the per-port heard list

    #[test]
    fn report_mh_reports_each_newly_heard_station_once() {
        let (mut core, _actions, state) = setup();
        let rx = |port: u8, raw: Vec<u8>| {
            run_reader(
                Cursor::new(frame(&rx_frame_push(port, &raw))),
                state.clone(),
                &NoNotify,
            )
        };
        // DB0PR -> DB0ME via D1* D2: heard from D1 (flag), next hop D2 (no flag)
        rx(1, ax25(&["DB0ME", "DB0PR", "D1", "D2"], 1, 0x01, None, b""));
        rx(1, ax25(&["CQ", "N0XYZ-7"], 0, 0x03, Some(0xF0), b"ui")); // UI: dest not recorded
        rx(2, ax25(&["DB0ME", "DB0AB"], 0, 0x22, Some(0xF0), b"x"));

        let report = |core: &mut BridgedCore, port: u8| {
            let r = crate::dispatch::dispatch(crate::protocol::cmd::L2_REPORT_MH, &[port], core);
            (r.status == crate::protocol::STATUS_OK).then(|| {
                assert_eq!(r.data.len(), 7, "exactly the 7-byte call");
                callsign::decode(&r.data[..7])
            })
        };
        assert_eq!(
            report(&mut core, 1).as_deref(),
            Some("N0XYZ-7"),
            "newest first"
        );
        assert_eq!(report(&mut core, 1).as_deref(), Some("D1"));
        assert_eq!(report(&mut core, 1), None, "D2 and CQ were never 'heard'");
        assert_eq!(report(&mut core, 2).as_deref(), Some("DB0AB"), "per port");
        assert_eq!(report(&mut core, 2), None);
        // heard again: reported again, with its new SSID (calls match on 6 chars)
        rx(1, ax25(&["CQ", "N0XYZ-9"], 0, 0x03, Some(0xF0), b""));
        assert_eq!(report(&mut core, 1).as_deref(), Some("N0XYZ-9"));
        // a frame *to* a station records it with the flag off, which takes back
        // a report still pending for it (as the original does)
        rx(1, ax25(&["DB0ME", "DB0QQ"], 0, 0x01, None, b"")); // DB0QQ flagged
        rx(1, ax25(&["DB0QQ", "DB0ME"], 0, 0x01, None, b"")); // to DB0QQ: flag off
        assert_eq!(report(&mut core, 1).as_deref(), Some("DB0ME"));
        assert_eq!(report(&mut core, 1), None);
    }

    #[test]
    fn the_heard_list_is_capped_and_ages_out() {
        let (_core, _actions, state) = setup();
        let t0 = Instant::now();
        let mut st = state.lock().unwrap();
        for n in 0..(MAX_HEARD + 5) {
            let raw = ax25(&["CQ", &format!("S{n}")], 0, 0x03, Some(0xF0), b"");
            st.record_heard(0, &parse_rx(&raw).unwrap(), t0);
        }
        assert_eq!(
            st.heard[&0].len(),
            MAX_HEARD,
            "new stations dropped while full"
        );
        let newest = callsign::decode(&st.heard[&0][0].call);
        assert_eq!(
            newest,
            format!("S{}", MAX_HEARD - 1),
            "S100.. were not added"
        );
        let later = t0 + HEARD_MAX_AGE;
        assert_eq!(st.report_mh(0, later), None, "all 180 s old: gone");
        assert!(st.heard[&0].is_empty());
    }

    #[test]
    fn trace_record_is_a_frame_descriptor_plus_payload() {
        // UI APRS <- DB0ABC-1 via DIGI1, PID F0, "hello", on port 2
        let raw = ax25_ui(&["APRS", "DB0ABC-1", "DIGI1"], 0xF0, b"hello");
        let rec = trace_record(2, 0, &raw).unwrap();
        assert_eq!(rec.len(), 0x28 + 7 + 5);
        assert_eq!(
            &rec[0x00..0x07],
            b"APRS  \x30",
            "dest (+0x00: _TODO: verify_)"
        );
        assert_eq!(
            &rec[0x07..0x0e],
            b"DB0ABC\x31",
            "src (+0x07: _TODO: verify_)"
        );
        assert_eq!(rec[0x0e], 1, "digi count");
        assert_eq!(rec[0x10], 2, "port");
        assert_eq!(rec[0x12], 0xF0, "PID");
        assert_eq!(rec[0x13], 0x0A, "UI");
        assert_eq!(&rec[0x1e..0x20], &5u16.to_le_bytes(), "payload length");
        assert_eq!(&rec[0x28..0x2f], b"DIGI1 \x30", "digi at +0x28");
        assert_eq!(&rec[0x28 + 7..], b"hello", "payload at 0x28 + 7n");
    }

    #[test]
    fn trace_record_drops_long_payloads_and_handles_non_info_frames() {
        let rec = trace_record(0, 1, &ax25_ui(&["A", "B"], 0xF0, &[b'x'; 300])).unwrap();
        assert_eq!(&rec[0x1e..0x20], &300u16.to_le_bytes());
        assert!(
            trace_record(0, 1, &ax25_ui(&["A", "B"], 0xF0, &[b'x'; 301])).is_none(),
            "> 300: the producer drops it"
        );
        // an RR (control 0x01): no PID, no payload
        let mut rr = ax25_ui(&["A", "B"], 0, b"");
        rr.truncate(14);
        rr.push(0x01);
        let rec = trace_record(0, 0, &rr).unwrap();
        assert_eq!((rec[0x12], rec[0x13], rec.len()), (0, frame_type::RR, 0x28));
        assert!(
            trace_record(0, 0, &[0x82, 0x84]).is_none(),
            "truncated address"
        );
    }

    #[test]
    fn trace_record_fills_the_whole_header() {
        // I-frame N(S)=3 N(R)=5 P=1, command (dest C=1, src C=0), DB0PR -> DB0ME
        // via D1* D2, sent (dir 1), port 1
        let mut raw = ax25(&["DB0ME", "DB0PR", "D1", "D2"], 1, 0xB6, Some(0xF0), b"hi");
        raw[6] |= 0x80; // dest C-bit
        raw[13] &= !0x20; // src SSID bit 0x20 clear = DAMA
        let rec = trace_record(1, 1, &raw).unwrap();
        assert_eq!(callsign::decode(&rec[0x00..0x07]), "DB0ME", "on-air dest");
        assert_eq!(callsign::decode(&rec[0x07..0x0e]), "DB0PR", "on-air src");
        assert_eq!((rec[0x0e], rec[0x0f], rec[0x10]), (2, 1, 1));
        assert_eq!(rec[0x11], 1, "C-bits differ: v2");
        assert_eq!((rec[0x12], rec[0x13]), (0xF0, frame_type::I));
        assert_eq!(
            (rec[0x14], rec[0x15]),
            (0x01, 0x40),
            "TX: I command 0x01, P 0x40"
        );
        let rx_rec = trace_record(1, 0, &raw).unwrap();
        assert_eq!((rx_rec[0x14], rx_rec[0x15]), (0x80, 0x10), "RX: 0x80, 0x10");
        assert_eq!((rec[0x16], rec[0x17]), (5, 3), "N(R), N(S)");
        assert_eq!(
            (rec[0x18], rec[0x19], rec[0x1a]),
            (1, 1, 0),
            "DAMA, TX, port byte"
        );
        assert_eq!(&rec[0x1e..0x20], &2u16.to_le_bytes());
        assert_eq!(&rec[0x28 + 14..], b"hi");
        // a v1 frame (both C-bits 0) and a response; N(S) only for I frames
        // measured TX: SABM with P -> cmd 0x80, P/F 0x40; DM with F -> 0, 0x01
        let mut sabm = ax25(&["A", "B"], 0, 0x3F, None, b"");
        sabm[6] |= 0x80;
        let t = trace_record(0, 1, &sabm).unwrap();
        assert_eq!(
            (t[0x13], t[0x14], t[0x15], t[0x19]),
            (frame_type::SABM, 0x80, 0x40, 1)
        );
        let mut dm = ax25(&["A", "B"], 0, 0x1F, None, b"");
        dm[13] |= 0x80;
        let t = trace_record(0, 1, &dm).unwrap();
        assert_eq!((t[0x13], t[0x14], t[0x15]), (frame_type::DM, 0, 0x01));
        let ua = trace_record(0, 0, &ax25(&["A", "B"], 0, 0x73, None, b"")).unwrap();
        assert_eq!(
            (ua[0x11], ua[0x13], ua[0x14], ua[0x15], ua[0x17]),
            (0, frame_type::UA, 0, 0x10, 0)
        );
    }

    #[test]
    fn monitor_slots_are_per_client_with_their_own_filter() {
        let (_core, _actions, state) = setup();
        let mut st = state.lock().unwrap();
        let rec = |port, dir, raw: &[u8]| trace_record(port, dir, raw).unwrap();
        let ui = ax25(&["CQ", "DB0PR"], 0, 0x03, Some(0xF0), b"text");
        let rr = ax25(&["DB0ME", "DB0PR"], 0, 0x01, None, b"");

        assert!(st.set_monitor(1, &[0xFF, 0xFF, 0, 3, 0])); // everything (flxtrace default)
        assert!(st.set_monitor(2, &[0x02, 0x00, 0x81, 0x01, 0])); // port 1, no S, header only, RX
        let mut call = vec![0xFF, 0xFF, 0x40, 0x03];
        call.extend_from_slice(&callsign::encode("DB0PR"));
        call.extend_from_slice(&[0, 0]);
        assert!(st.set_monitor(3, &call)); // only DB0PR, keep +0x1a

        st.push_monitor(&rec(1, 0, &ui));
        st.push_monitor(&rec(1, 0, &rr)); // slot 2 drops RR
        st.push_monitor(&rec(0, 0, &ui)); // slot 2: wrong port
        st.push_monitor(&rec(1, 1, &ui)); // slot 2: TX not wanted
        st.push_monitor(&rec(
            1,
            0,
            &ax25(&["CQ", "N0XYZ"], 0, 0x03, Some(0xF0), b""),
        )); // slot 3 drops it, slot 2 keeps it

        let n = |st: &mut State, pid| st.monitor_slot(pid).unwrap().queue.len();
        assert_eq!((n(&mut st, 1), n(&mut st, 2), n(&mut st, 3)), (5, 2, 4));
        let r2 = st.monitor_slot(2).unwrap().queue.pop_front().unwrap();
        assert_eq!(
            (r2.len(), &r2[0x1e..0x20]),
            (0x28, &[0u8, 0][..]),
            "header only"
        );

        st.clr_monitor(2);
        assert!(st.monitor_slot(2).is_none());
        for pid in 10..30 {
            st.set_monitor(pid, &[0xFF, 0xFF, 0, 3, 0]);
        }
        assert_eq!(st.monitors.len(), MAX_MONITOR_SLOTS, "at most 20");
        // a slot that piles up 1000 records is dropped
        for _ in 0..MONITOR_QUEUE_MAX {
            st.push_monitor(&rec(1, 0, &ui));
        }
        assert!(st.monitor_slot(1).is_none());
    }

    #[test]
    fn monitor_records_carry_the_qso_at_0x24_by_profile_and_ax_exit_frees_the_slot() {
        let (mut core, actions, state) = setup();
        core.set_caller(5);
        core.set_monitor(&[0xFF, 0xFF, 0, 3, 0]);
        let q = core.init_qso(&build_descriptor(b"DB0ME", b"DB0PR"), 1);
        state.lock().unwrap().set_link_state(q, link::CONNECTED);
        let push = |dir: u8, raw: Vec<u8>| {
            let mut b = vec![push::MONITOR, 0, dir];
            b.extend_from_slice(&raw);
            apply_push(&b, &state);
        };
        push(0, ax25(&["DB0ME", "DB0PR"], 0, 0x01, None, b"")); // RX from the peer
        push(1, ax25(&["DB0PR", "DB0ME"], 0, 0x01, None, b"")); // TX to it
        push(0, ax25(&["DB0ME", "N0XYZ"], 0, 0x01, None, b"")); // someone else
                                                                // +0x24 (NT, 2002): the QSO for link frames, 0 for others
        for want in [q, q, 0] {
            let r = core.get_monitor();
            assert_eq!(&r[0x24..0x26], &want.to_le_bytes());
        }
        // legacy (2000): 0 in every record
        state.lock().unwrap().legacy = true;
        push(1, ax25(&["DB0PR", "DB0ME"], 0, 0x01, None, b""));
        assert_eq!(&core.get_monitor()[0x24..0x26], &[0, 0]);
        core.ax_exit();
        assert!(!core.chk_monitor());
        assert_eq!(
            actions.0.lock().unwrap().last().unwrap(),
            &vec![action::MONITOR_SET, 0],
            "no slot left: the core stops tracing"
        );
    }

    #[test]
    fn routes_push_populates_state_and_notifies() {
        let (_core, _actions, state) = setup();
        let notify = CountNotify::default();
        // DB0FBB via DB0PR (metric 2, type 3); DB0ABC via port 1 (metric 1, type 4)
        let mut body = vec![push::ROUTES];
        body.extend_from_slice(b"DB0FBB\0DB0PR\0");
        body.extend_from_slice(&[2, 3]);
        body.extend_from_slice(b"DB0ABC\0#1\0");
        body.extend_from_slice(&[1, 4]);

        run_reader(Cursor::new(frame(&body)), state.clone(), &notify);

        assert_eq!(notify.routes.get(), 1);
        let st = state.lock().unwrap();
        assert_eq!(st.routes().len(), 2);
        assert_eq!(st.route_change(), 1);
    }

    #[test]
    fn param_commands_round_trip_via_dispatch() {
        use crate::dispatch::dispatch;
        use crate::protocol::cmd;
        let (mut core, _actions, _state) = setup();

        let r = dispatch(cmd::SET_TXDELAY, &[0, 30], &mut core);
        assert!(r.keep_status, "void: status untouched");
        let r = dispatch(cmd::GET_TXDELAY, &[0], &mut core);
        assert_eq!(
            (r.status, r.data),
            (30, vec![30, 0, 0, 0]),
            "status = the value"
        );
        // an untouched channel/param reads 0 (get_chmode is a u16)
        assert_eq!(dispatch(cmd::GET_CHMODE, &[0], &mut core).status, 0);
        // set_chmode {u8 chan; u16 mode; u16 baud} -> u8 1; both read back
        let r = dispatch(cmd::SET_CHMODE, &[2, 0x34, 0x12, 0x80, 0x25], &mut core);
        assert_eq!(r.status, 1);
        let r = dispatch(cmd::GET_CHMODE, &[2], &mut core);
        assert_eq!(
            (r.status, &r.data[..2]),
            (0x1234, &[0x34u8, 0x12][..]),
            "u16"
        );
        // the baud goes to the driver only (measured 2002): get_chbaud unchanged
        assert_eq!(dispatch(cmd::GET_CHBAUD, &[2], &mut core).status, 0);
        assert_eq!(
            dispatch(cmd::SET_CHMODE, &[16, 0, 0, 0, 0], &mut core).status,
            0
        );
        assert_eq!(
            dispatch(cmd::SET_CHMODE, &[2, 0], &mut core).status,
            0,
            "short"
        );
    }

    #[test]
    fn ch_state_masks_by_profile_and_ch_active_means_bound() {
        let (mut core, _, state) = setup();
        assert_eq!((core.ch_state(3), core.ch_active(3)), (0, 0), "unbound");
        // AXIP-like channel: needs no CSMA
        apply_push(&[push::CH_STATE, 3, 0x08], &state);
        assert_eq!((core.ch_state(3), core.ch_active(3)), (8, 1));
        // calibrating (0x04) and the low bits show in NT, not in legacy
        apply_push(&[push::CH_STATE, 3, 0x7F], &state);
        assert_eq!(core.ch_state(3), 0x7B);
        state.lock().unwrap().legacy = true;
        assert_eq!(core.ch_state(3), 0x78);
    }

    #[test]
    fn l2_stat_link_selectors_and_get_stat() {
        let (mut core, _, state) = setup();
        let mut d = build_descriptor(b"DB0ME", b"DB0PR");
        d[desc::PORT] = 2;
        let q = core.init_qso(&d, 1);
        state.lock().unwrap().set_link_state(q, link::CONNECTED);
        // a fresh link: SRTT 40 ticks, x 32 = 1280; no retransmissions; budget 12
        assert_eq!(
            (
                core.stat(3, q),
                core.stat(4, q),
                core.stat(7, q),
                core.stat(8, q)
            ),
            (0, 40, 1280, 12)
        );
        // func 5: ticks since the link last sent
        apply_push(&[push::TX_STATUS, q as u8, 0, 1, 0], &state);
        assert!(core.stat(5, q) <= 1);
        // func 10: 1 while DCD holds a half-duplex channel, 0 on a duplex one
        apply_push(&[push::CH_STATE, 2, 0x10], &state);
        assert_eq!(core.stat(10, q), 1);
        apply_push(&[push::CH_STATE, 2, 0x18], &state);
        assert_eq!(core.stat(10, q), 0);
        // get_stat: dword 3 = sent, dword 4 = received; a reset read is zeros
        let frames = |s: u32, r: u32| {
            let mut b = vec![push::CH_FRAMES, 2];
            b.extend(s.to_le_bytes());
            b.extend(r.to_le_bytes());
            b
        };
        apply_push(&frames(2, 4), &state);
        let w = core.get_stat(2, false);
        assert_eq!((w[3], w[4]), (2, 4));
        assert_eq!(core.get_stat(2, true), [0; 10]);
        apply_push(&frames(3, 4), &state);
        assert_eq!(core.get_stat(2, false)[3], 1);
        // LINK_STATS: func 3 = retries, 4 = SRTT ticks, 7 = 4 x 32
        let mut b = vec![push::LINK_STATS];
        b.extend(q.to_le_bytes());
        b.extend([3, 0x15, 0]);
        apply_push(&b, &state);
        assert_eq!(
            (core.stat(3, q), core.stat(4, q), core.stat(7, q)),
            (3, 0x15, 0x2A0)
        );
        let r = crate::dispatch::dispatch(crate::protocol::cmd::GET_STAT, &[2, 0], &mut core);
        assert_eq!(r.data.len(), 40);
    }

    #[test]
    fn chmode_word_comes_from_the_core_and_goes_back_to_it() {
        use crate::dispatch::dispatch;
        use crate::protocol::cmd;
        let (mut core, actions, state) = setup();
        // the core's CH_MODE push seeds get_chmode with the port mode word (x|s|u)
        apply_push(&[push::CH_MODE, 1, 0x08, 0x88], &state);
        assert_eq!(dispatch(cmd::GET_CHMODE, &[1], &mut core).status, 0x8808);
        // set_chmode stores the full word and hands it to the core
        dispatch(cmd::SET_CHMODE, &[1, 0x01, 0x80, 0x80, 0x25], &mut core);
        assert_eq!(dispatch(cmd::GET_CHMODE, &[1], &mut core).status, 0x8001);
        let sent = actions.0.lock().unwrap().clone();
        assert!(
            sent.contains(&vec![action::SET_CHMODE, 1, 0x01, 0x80]),
            "{sent:?}"
        );
        // set_txdelay does not
        dispatch(cmd::SET_TXDELAY, &[1, 30], &mut core);
        assert_eq!(actions.0.lock().unwrap().len(), sent.len());
    }

    #[test]
    fn mc_register_set_link_and_l1_init() {
        use crate::dispatch::dispatch;
        use crate::protocol::cmd;
        let (mut core, actions, state) = setup();
        let r = dispatch(cmd::GET_MC, &[], &mut core);
        assert_eq!((r.status, r.data), (1, vec![0u8; 7]), "unset: 7 bytes");
        dispatch(cmd::SET_MC, b"DB0ME \x31", &mut core);
        assert_eq!(
            &dispatch(cmd::GET_MC, &[], &mut core).data[..7],
            b"DB0ME \x31"
        );
        assert!(dispatch(cmd::SET_MC, b"DB0", &mut core).keep_status, "void");

        dispatch(cmd::L2_SET_LINK, &[3, 0, 9, 0], &mut core);
        assert_eq!(
            *actions.0.lock().unwrap(),
            vec![vec![action::SET_LINK, 3, 0, 9, 0]]
        );

        // the loop channel 15 is always active
        assert_eq!(dispatch(cmd::L1_INIT, &[], &mut core).status, 1);
        apply_push(&[push::CH_STATE, 1, 8], &state);
        assert_eq!(dispatch(cmd::L1_INIT, &[], &mut core).status, 1);

        // FLEXCTL 2002's driver queries: no FlexNet drivers behind the ports
        apply_push(b"\x85\x01KISS\0", &state);
        assert_eq!(
            dispatch(cmd::DOK, &[1], &mut core).status,
            1,
            "port 1 served"
        );
        assert_eq!(dispatch(cmd::DOK, &[2], &mut core).status, 0);
        assert_eq!(dispatch(cmd::L1_ZCH, &[1], &mut core).status, 0);
        assert_eq!(dispatch(cmd::CHHCFG, &[15], &mut core).status, 2);
        // a bound channel: chhcfg 2, cdrv 1; unbound 0; channel 15 (which
        // crashes the original's cdrv) answers like an unbound channel
        assert_eq!(dispatch(cmd::CHHCFG, &[1], &mut core).status, 2);
        assert_eq!(dispatch(cmd::CHHCFG, &[2], &mut core).status, 0);
        assert_eq!(
            dispatch(cmd::CDRV, &[1, 0, 0, 0, 0, 0], &mut core).status,
            1
        );
        assert_eq!(
            dispatch(cmd::CDRV, &[15, 0, 0, 0, 0, 0], &mut core).status,
            0
        );
        let r = dispatch(cmd::CFG_INFO, &[15], &mut core);
        assert!(r.keep_status, "cfg_info writes no status");
        assert_eq!(r.data, b"\0", "channel 15: empty (measured)");
        assert_eq!(dispatch(cmd::CFG_INFO, &[1], &mut core).data, vec![0]);
    }

    #[test]
    fn send_frame_needs_an_allocated_buffer() {
        // analysis vector l2_send_frame.help: l2_ialloc(1,5) then the record
        let (mut core, actions, _) = setup();
        let q = core.init_qso(&build_descriptor(b"DB0ME", b"DB0PR"), 1);
        core.send_frame(q, 0xF0, b"HELP\r");
        assert!(
            actions.0.lock().unwrap().is_empty(),
            "no l2_ialloc: dropped"
        );
        assert!(core.ialloc(q, 5));
        core.send_frame(q, 0xCC, b"HELP\r");
        assert_eq!(
            *actions.0.lock().unwrap(),
            vec![[&[action::SEND, 1, 0, 0xCC], b"HELP\r".as_ref()].concat()],
            "one I-frame with the record's PID"
        );
        core.send_frame(q, 0xF0, b"again");
        assert_eq!(actions.0.lock().unwrap().len(), 1, "the buffer is used up");
    }

    // ---- the TX buffer model: analysis vectors tx_model.* (sequences of
    // mailbox requests through the dispatcher)

    fn run(core: &mut BridgedCore, seq: &[(u8, &[u8])]) {
        for (c, req) in seq {
            crate::dispatch::dispatch(*c, req, core);
        }
    }

    #[test]
    fn tx_model_send_char_batch_is_one_i_frame() {
        use crate::protocol::cmd;
        let (mut core, actions, _) = setup();
        assert_eq!(core.init_qso(&build_descriptor(b"DB0ME", b"DB0PR"), 1), 1);
        let mut seq: Vec<(u8, &[u8])> = vec![(cmd::L2_IALLOC, &[1, 0, 5, 0])];
        for ch in [
            b"\x01\x00h",
            b"\x01\x00e",
            b"\x01\x00l",
            b"\x01\x00l",
            b"\x01\x00o",
        ] {
            seq.push((cmd::L2_SEND_CHAR, ch));
        }
        run(&mut core, &seq);
        assert!(
            actions.0.lock().unwrap().is_empty(),
            "nothing before l2_bef(7)"
        );
        run(&mut core, &[(cmd::L2_BEF, &[7, 1, 0])]);
        assert_eq!(
            *actions.0.lock().unwrap(),
            vec![[&[action::SEND, 1, 0, 0xF0], b"hello".as_ref()].concat()],
            "exactly one I-frame 'hello', not five 1-byte frames"
        );
        assert_eq!(core.stat(1, 1), 1, "backlog: one I-frame queued");
    }

    #[test]
    fn tx_model_puts_rules_and_no_ialloc() {
        use crate::protocol::cmd;
        let (mut core, actions, _) = setup();
        core.init_qso(&build_descriptor(b"DB0ME", b"DB0PR"), 1);
        // no buffer: the char (and a puts) is dropped
        run(
            &mut core,
            &[
                (cmd::L2_SEND_CHAR, b"\x01\x00x"),
                (cmd::L2_PUTS, b"\x01\x00U\r\x00"),
                (cmd::L2_BEF, &[7, 1, 0]),
            ],
        );
        assert!(
            actions.0.lock().unwrap().is_empty(),
            "silent without l2_ialloc"
        );
        // tab -> blanks to the next multiple of 8, \n -> \r; the string ends at NUL
        run(
            &mut core,
            &[
                (cmd::L2_IALLOC, &[1, 0, 16, 0]),
                (cmd::L2_PUTS, b"\x01\x00a\tb\n\x00junk"),
                (cmd::L2_BEF, &[7, 1, 0]),
            ],
        );
        assert_eq!(
            *actions.0.lock().unwrap(),
            vec![[&[action::SEND, 1, 0, 0xF0], b"a       b\r".as_ref()].concat()]
        );
    }

    #[test]
    fn tx_model_buffers_fill_commit_and_refuse() {
        let (mut core, actions, state) = setup();
        let q = core.init_qso(&build_descriptor(b"DB0ME", b"DB0PR"), 1);
        // 300 bytes on a mode-1 QSO: two 256-byte buffers; a full one is queued
        // when the next char comes
        assert!(core.ialloc(q, 300));
        core.set_pid(q, 0xCC); // later: the allocated buffers keep their PID
        for _ in 0..257 {
            core.send_char(q, b'x');
        }
        {
            let sent = actions.0.lock().unwrap();
            let sends: Vec<_> = sent.iter().filter(|a| a[0] == action::SEND).collect();
            assert_eq!(sends.len(), 1);
            assert_eq!((sends[0][3], sends[0].len() - 4), (0xF0, 256));
        }
        assert!(core.ialloc(q, 100), "the second buffer still has 255 bytes");
        // limits: more than 10 buffers, more than 300 bytes per buffer (mode 2)
        assert!(!core.ialloc(q, 255 + 10 * 256 + 1));
        let mut d2 = build_descriptor(b"DB0ME", b"DB0XY");
        d2[desc::PORT] = 1;
        let q2 = core.init_qso(&d2, 2);
        assert!(!core.ialloc(q2, 301) && core.ialloc(q2, 300));
        // flow control: 14 I-frames outstanding, or a busy peer with 2
        state.lock().unwrap().tx_status.insert(q2, (14, 0));
        assert!(!core.ialloc(q2, 400 - 300 + 300), "backlog 14");
        state.lock().unwrap().tx_status.insert(q2, (2, 0x10));
        assert!(!core.ialloc(q2, 301 + 50));
        state.lock().unwrap().tx_status.insert(q2, (1, 0x10));
        assert!(core.ialloc(q2, 300 + 50), "small, backlog < 2");
        // a disconnect request stops l2_ialloc
        core.bef(4, q2);
        assert!(!core.ialloc(q2, 1000));
        assert_eq!(
            core.stat(0, q2) & 0x18,
            0x10,
            "peer busy shows in l2_stat(0)"
        );
    }

    #[test]
    fn tx_status_pushes_set_the_backlog_and_flags() {
        let (mut core, _, state) = setup();
        let q = core.init_qso(&build_descriptor(b"DB0ME", b"DB0PR"), 1);
        apply_push(&[push::TX_STATUS, q as u8, 0, 3, 0x08], &state);
        assert_eq!((core.stat(1, q), core.stat(0, q)), (3, 0x08));
    }

    #[test]
    fn shutdown_fires_once_at_eof_after_folding_pushes() {
        let (mut core, _actions, state) = setup();
        let stream = frame(&[push::RX, 7, 0, 0xF0, b'a']);
        let closed = std::cell::Cell::new(0);
        run_reader_then(Cursor::new(stream), state, &NoNotify, || {
            closed.set(closed.get() + 1)
        });
        assert_eq!(closed.get(), 1);
        assert_eq!(
            core.get_i(7),
            Some((0xF0, b"a".to_vec())),
            "push folded before close"
        );
    }

    #[test]
    fn shutdown_fires_on_a_truncated_frame() {
        let (_core, _actions, state) = setup();
        // A length prefix promising 10 bytes, then the stream ends.
        let mut stream = 10u32.to_be_bytes().to_vec();
        stream.extend_from_slice(b"abc");
        let closed = std::cell::Cell::new(false);
        run_reader_then(Cursor::new(stream), state, &NoNotify, || closed.set(true));
        assert!(closed.get());
    }

    // The production shape: the reader thread blocks on a real OS pipe (the
    // Port's stdin) while the "server" waits elsewhere; only closing the write
    // end (the BEAM closing the Port) triggers the shutdown callback.
    #[test]
    fn shutdown_waits_for_the_pipe_writer_to_close() {
        use std::io::Write;
        use std::sync::mpsc;
        use std::time::Duration;

        let (reader, mut writer) = std::io::pipe().expect("pipe");
        let state: SharedState = Arc::new(Mutex::new(State::default()));
        let (tx, rx) = mpsc::channel();
        let reader_state = state.clone();
        let t = std::thread::spawn(move || {
            run_reader_then(reader, reader_state, &NoNotify, move || {
                tx.send(()).unwrap()
            });
        });

        writer
            .write_all(&frame(&[push::RX, 3, 0, 0xF0, b'z']))
            .unwrap();
        writer.flush().unwrap();
        assert!(
            rx.recv_timeout(Duration::from_millis(200)).is_err(),
            "no shutdown while the core still holds the pipe open"
        );

        drop(writer);
        rx.recv_timeout(Duration::from_secs(5))
            .expect("shutdown callback after the writer closed");
        t.join().unwrap();
        let mut core = BridgedCore::new(Arc::new(VecActions::default()), state);
        assert_eq!(core.get_i(3), Some((0xF0, b"z".to_vec())));
    }
}
