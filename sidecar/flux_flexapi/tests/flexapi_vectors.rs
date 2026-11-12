//! The shared FlexNet-API vectors (`test/vectors/flexapi-vectors.json`, the
//! exported vector set, see `flexapi-vectors.source`) run against the
//! sidecar's mailbox server: every request goes through `serve_request` on a
//! real 1224-byte mailbox, as a client would send it.
//!
//! Grade-aware: a failing `derived` or `measured` vector is a test failure (or a
//! vector to report as wrong). Vectors that cannot be replayed without the
//! original's session (QSO numbers, link states and traffic of the measured session)
//! or that describe a shape only are counted as skipped, with the reason. The
//! summary is printed with `cargo test -- --nocapture`.

use flux_flexapi::bridge::{self, push, ActionOut, NoNotify};
use flux_flexapi::protocol::cmd;
use flux_flexapi::{serve_request, BridgedCore, MailboxView, SharedState, MAILBOX_SIZE};
use serde_json::Value;
use std::collections::BTreeMap;
use std::io::Cursor;
use std::sync::{Arc, Mutex};
use std::time::Duration;

const VECTORS: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../test/vectors/flexapi-vectors.json"
));

const REQ_OFF: usize = 24;
const REPLY_OFF: usize = 624;
const REPLY_LEN: usize = 600;
const STALE: u32 = 0xDEAD_BEEF;

#[derive(Default, Clone)]
struct Sink(Arc<Mutex<Vec<Vec<u8>>>>);
impl ActionOut for Sink {
    fn emit(&self, body: &[u8]) {
        self.0.lock().unwrap().push(body.to_vec());
    }
}

struct Out {
    status: u32,
    reply: Vec<u8>,
    echo_ok: bool,
}

impl Out {
    /// Reply bytes written (the area was pre-filled with 0xCC, as in the measurement).
    fn written(&self) -> usize {
        self.reply
            .iter()
            .rposition(|&b| b != 0xCC)
            .map_or(0, |i| i + 1)
    }
}

struct Rig {
    core: BridgedCore,
    sink: Sink,
    state: SharedState,
    mb: Vec<u8>,
}

impl Rig {
    /// A station with port 0 up (ident "AXUDP") and the core's READY in.
    fn new() -> Self {
        let sink = Sink::default();
        let state: SharedState = Arc::new(Mutex::new(Default::default()));
        let mut core = BridgedCore::new(Arc::new(sink.clone()), state.clone());
        core.ready_wait = Duration::from_millis(10);
        let rig = Rig {
            core,
            sink,
            state,
            mb: vec![0u8; MAILBOX_SIZE],
        };
        rig.push(&[push::CH_STATE, 0, 1]);
        rig.push(b"\x85\x00AXUDP\0");
        rig.push(&[push::READY]);
        rig
    }

    fn push(&self, body: &[u8]) {
        bridge::run_reader(
            Cursor::new(bridge::frame(body)),
            self.state.clone(),
            &NoNotify,
        );
    }

    /// One mailbox exchange: status pre-set to 0xDEADBEEF, reply area 0xCC.
    fn call(&mut self, c: u8, req: &[u8]) -> Out {
        {
            let mut mb = MailboxView::new(&mut self.mb);
            mb.set_status(STALE);
            mb.set_req_pid(7);
            mb.set_cmd(c as u32);
        }
        self.mb[REQ_OFF..REQ_OFF + 600].fill(0);
        let n = req.len().min(600);
        self.mb[REQ_OFF..REQ_OFF + n].copy_from_slice(&req[..n]);
        self.mb[REPLY_OFF..REPLY_OFF + REPLY_LEN].fill(0xCC);
        assert!(serve_request(&mut self.mb, &mut self.core));
        let mb = MailboxView::new(&mut self.mb);
        let echo_ok = mb.ack_pid() == 7 && mb.cmd_echo() == c as u32 && mb.cmd() == 0;
        Out {
            status: mb.status(),
            reply: self.mb[REPLY_OFF..REPLY_OFF + REPLY_LEN].to_vec(),
            echo_ok,
        }
    }

    /// SEND actions so far: (qso, pid, info).
    fn sends(&self) -> Vec<(u16, u8, Vec<u8>)> {
        self.sink
            .0
            .lock()
            .unwrap()
            .iter()
            .filter(|a| a[0] == 0x11)
            .map(|a| (u16::from_le_bytes([a[1], a[2]]), a[3], a[4..].to_vec()))
            .collect()
    }

    /// QSO 1 as the vectors assume it: l2_init_qso(build_frame.1 reply, 1).
    fn open_qso_1(&mut self) {
        let d = self.call(cmd::BUILD_FRAME, b"N0PAX-3\0N0NOD\0").reply[..96].to_vec();
        let mut req = d;
        req.push(1);
        let r = self.call(cmd::L2_INIT_QSO, &req);
        assert_eq!(r.status, 1, "QSO 1");
    }
}

/// Hex tokens -> bytes; `cc` tokens are None when `cc_is_free`.
fn hex(s: &str, cc_is_free: bool) -> Vec<Option<u8>> {
    s.split_whitespace()
        .filter_map(|t| {
            if cc_is_free && t.eq_ignore_ascii_case("cc") {
                return Some(None);
            }
            u8::from_str_radix(t, 16).ok().map(Some)
        })
        .collect()
}

fn bytes(s: &str) -> Vec<u8> {
    hex(s, false).into_iter().flatten().collect()
}

fn match_hex(got: &[u8], want: &[Option<u8>]) -> Result<(), String> {
    for (i, w) in want.iter().enumerate() {
        if let Some(w) = w {
            if got.get(i) != Some(w) {
                return Err(format!(
                    "byte {i:#x}: got {:02x?}, want {w:02x}",
                    got.get(i)
                ));
            }
        }
    }
    Ok(())
}

fn match_fields(got: &[u8], fields: &Value) -> Result<(), String> {
    for f in fields.as_array().into_iter().flatten() {
        let Some(h) = f["hex"].as_str() else { continue };
        let off = f["off"].as_u64().unwrap() as usize;
        let want = hex(h, false);
        match_hex(&got[off.min(got.len())..], &want)
            .map_err(|e| format!("field {} (+{off:#x}): {e}", f["name"]))?;
    }
    Ok(())
}

/// The expected status in a vector: a number, or text with a leading number.
fn status_num(v: &Value) -> Option<u32> {
    match v {
        Value::Number(n) => n.as_u64().map(|n| n as u32),
        Value::String(s) => s.split_whitespace().next()?.parse().ok(),
        _ => None,
    }
}

enum Res {
    Pass,
    Skip(&'static str),
    Fail(String),
}

/// Opcodes whose result is a scalar in `status` (a 4-byte reply dword).
const SCALAR: &[u8] = &[
    0x05, 0x08, 0x0d, 0x0f, 0x11, 0x15, 0x16, 0x18, 0x1a, 0x1d, 0x1e, 0x1f, 0x22, 0x23, 0x24, 0x27,
    0x29, 0x2a, 0x36, 0x3a, 0x3c, 0x3d, 0x3e,
];

fn opcode(v: &Value) -> Option<u8> {
    let s = v["opcode"].as_str()?;
    u8::from_str_radix(s.trim_start_matches("0x"), 16).ok()
}

/// On-air frames for the listen-slot vectors (address field per AX.25).
fn addr(call: &str, ssid: u8, c: bool, last: bool) -> Vec<u8> {
    let mut a: Vec<u8> = format!("{call:<6}").bytes().map(|b| b << 1).collect();
    a.push(0x60 | (ssid << 1) | if c { 0x80 } else { 0 } | last as u8);
    a
}

/// Preconditions the harness can set up, by vector id.
fn setup(rig: &mut Rig, id: &str) {
    rig.open_qso_1();
    match id {
        "l2_stat.0.connecting" => {
            rig.call(cmd::L2_BEF, &[1, 1, 0]);
        }
        "l2_stat.0.connected" => rig.push(&[push::LINK_STATE, 1, 0, 5]),
        "l2_stat.0.connected_rx" => {
            rig.push(&[push::LINK_STATE, 1, 0, 5]);
            rig.push(b"\x80\x01\x00\xf0HELLO");
        }
        "l2_stat.0.disconnecting" => rig.push(&[push::LINK_STATE, 1, 0, 4]),
        "l2_get_i.data" | "l2_stat.6" | "l2_stat.9" => rig.push(b"\x80\x01\x00\xf0HELLO"),
        "l2_stat.1" => {
            rig.call(cmd::L2_IALLOC, &[1, 0, 5, 0]);
            rig.call(cmd::L2_SEND_FRAME, b"\x01\x00\x05\x00\xf0HELP\r");
        }
        "l2_send_frame.help" => {
            rig.call(cmd::L2_IALLOC, &[1, 0, 5, 0]);
        }
        "l2_get_sabm.hit" => {
            rig.call(cmd::L2_GET_SABM, b"N0PAX-3\0");
            let mut b = vec![push::INCOMING, 1, 0, 0];
            b.extend(addr("N0PAX", 3, true, false));
            b.extend(addr("N0NOD", 0, false, true));
            b.push(0x3F);
            rig.push(&b);
        }
        "l2_get_ui.hit" => {
            rig.call(0x07, b"N0PAX\0");
            let mut b = vec![push::RX_FRAME, 0];
            b.extend(addr("N0PAX", 0, true, false));
            b.extend(addr("N0NOD", 0, false, true));
            b.extend([0x03, 0xF0, b'h', b'i']);
            rig.push(&b);
        }
        "l2_chk_monitor.slot" => {
            rig.call(cmd::L2_SET_MONITOR, &[0xFF, 0xFF, 0, 3, 0]);
        }
        _ => {}
    }
}

/// l2_stat values the vectors state in their precondition text.
fn l2_stat_expect(id: &str) -> Option<u32> {
    Some(match id {
        "l2_stat.1" => 1,
        "l2_stat.2" => 2,
        "l2_stat.6" => 5,
        "l2_stat.9" => 1,
        "l2_stat.10" => 0,
        "l2_stat.11" => 0,
        "l2_stat.chan.0x20" => 1,
        _ => return None,
    })
}

fn run_sequence(v: &Value) -> Res {
    let id = v["id"].as_str().unwrap();
    let mut rig = Rig::new();
    rig.open_qso_1();
    for step in v["sequence"].as_array().unwrap() {
        let c =
            u8::from_str_radix(step["cmd"].as_str().unwrap().trim_start_matches("0x"), 16).unwrap();
        rig.call(c, &bytes(step["hex"].as_str().unwrap()));
    }
    let want: Vec<Vec<u8>> = match id {
        "tx_model.send_char_batch" => vec![b"hello".to_vec()],
        "tx_model.puts_rules" => vec![b"a       b\r".to_vec()],
        "tx_model.no_ialloc" => vec![],
        _ => return Res::Skip("sequence without an on-air expectation the harness knows"),
    };
    let got: Vec<Vec<u8>> = rig.sends().into_iter().map(|(_, _, d)| d).collect();
    if got == want {
        Res::Pass
    } else {
        Res::Fail(format!("on air {got:?}, want {want:?}"))
    }
}

fn run_record_layout(v: &Value) -> Res {
    let mut rig = Rig::new();
    rig.call(cmd::L2_SET_MONITOR, &[0xFF, 0xFF, 0, 3, 0]);
    let mut b = vec![push::MONITOR, 0, 0];
    b.extend(bytes(v["onair"]["hex"].as_str().unwrap()));
    rig.push(&b);
    let r = rig.call(cmd::L2_GET_MONITOR, &[]);
    if r.status != 1 {
        return Res::Fail(format!("status {}", r.status));
    }
    match match_fields(&r.reply, &v["reply"]["fields"]) {
        Ok(()) => Res::Pass,
        Err(e) => Res::Fail(e),
    }
}

/// Which side of the mailbox a vector exercises. The schema has no explicit
/// field for it, so it is derived from the vector's shape. Anything this
/// cannot place is a test **failure**: a new shape is classified here on
/// purpose, not silently skipped and not left to panic in a runner.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
enum Side {
    /// One or more mailbox exchanges: the server's job, replayed below.
    Mailbox,
    /// Computed inside `Flxapi32.dll` with no mailbox exchange (e.g.
    /// `axr_store_route`, which works on the AXR shared region). The shim's
    /// tests check these (`sidecar/flxapi32/src/vectors_test.rs`).
    Client,
    /// A layout or a cross-cutting rule: nothing to replay.
    Shape,
}

fn side(v: &Value) -> Result<Side, String> {
    match v["kind"].as_str().unwrap_or("") {
        "layout" | "rule" => Ok(Side::Shape),
        // The monitor record the server builds from an on-air frame.
        "record_layout" => Ok(Side::Mailbox),
        "request" | "request_reply" => match opcode(v) {
            Some(_) => Ok(Side::Mailbox),
            None => Err("request vector without an opcode".into()),
        },
        "sequence" => match v["sequence"].as_array() {
            Some(steps)
                if !steps.is_empty()
                    && steps
                        .iter()
                        .all(|s| s["cmd"].is_string() && s["hex"].is_string()) =>
            {
                Ok(Side::Mailbox)
            }
            Some(_) => Err("sequence whose steps are not all mailbox calls".into()),
            None if v["call"].is_string() => Ok(Side::Client),
            None => Err("sequence with neither mailbox steps nor a client call".into()),
        },
        k => Err(format!("unknown kind {k:?}")),
    }
}

/// Replays one `Side::Mailbox` vector against the server.
fn run(v: &Value) -> Res {
    let id = v["id"].as_str().unwrap();
    let kind = v["kind"].as_str().unwrap();
    let grade = v["provenance"]["grade"].as_str().unwrap_or("");
    let reply = &v["reply"];
    let compare = reply["compare"].as_str().unwrap_or("");
    match kind {
        "record_layout" => return run_record_layout(v),
        "sequence" => return run_sequence(v),
        _ => {}
    }
    // `side()` admitted this vector as Mailbox, which for these kinds means it has one.
    if id.starts_with("measured2002.") {
        return Res::Skip("2002 session: replayed in order by the_2002_session_replays");
    }
    let op = opcode(v).expect("Mailbox request vector without an opcode");
    let req = bytes(v["request"]["hex"].as_str().unwrap_or(""));
    let mut rig = Rig::new();
    if op == 0 {
        // cmd 0 is "no request pending": the server must not answer at all
        rig.mb.fill(0);
        return if serve_request(&mut rig.mb, &mut rig.core) {
            Res::Fail("answered cmd 0".into())
        } else {
            Res::Pass
        };
    }

    // Measured vectors come from one session against the original (its QSO numbers, link
    // states, traffic, driver). Only what does not depend on that is replayed.
    if grade == "measured" && id.starts_with("measured.") {
        // "No case" in the measured build only (schema: no_case_in): FluxNet
        // serves the other build's case, so the stale status does not apply.
        if v["no_case_in"].as_array().is_some_and(|b| !b.is_empty()) {
            return Res::Skip("no case in the measured build; FluxNet serves the other build's");
        }
        let r = rig.call(op, &req);
        if !r.echo_ok {
            return Res::Fail("echo fields / cmd not cleared".into());
        }
        return match compare {
            "echo_only" => untouched(&r),
            "width" | "status+hex_cc" | "status+hex" | "hex_cc+status_nonzero"
                if SCALAR.contains(&op) =>
            {
                let want = reply["written_bytes"].as_u64().unwrap_or(4) as usize;
                if r.written() <= want && want == 4 {
                    Res::Pass
                } else {
                    Res::Fail(format!(
                        "scalar reply wrote {} bytes, want {want}",
                        r.written()
                    ))
                }
            }
            // build_frame: the generator masks the dead bytes as cc (0583487)
            _ if op == cmd::BUILD_FRAME => {
                match match_hex(&r.reply, &hex(reply["hex"].as_str().unwrap_or(""), true)) {
                    Ok(()) => Res::Pass,
                    Err(e) => Res::Fail(e),
                }
            }
            _ => Res::Skip("state of the measured session (or its driver/version text)"),
        };
    }

    setup(&mut rig, id);
    let r = rig.call(op, &req);
    if !r.echo_ok {
        return Res::Fail("echo fields / cmd not cleared".into());
    }
    let status_ok = || -> Result<(), String> {
        match &reply["status"] {
            Value::Null => Ok(()),
            s if s.as_str().is_some_and(|t| t.contains("nonzero")) => {
                if r.status != 0 && r.status != STALE {
                    Ok(())
                } else {
                    Err(format!("status {:#x}, want nonzero", r.status))
                }
            }
            s if s.as_str() == Some("that qso") => (r.status == 1)
                .then_some(())
                .ok_or(format!("status {}, want QSO 1", r.status)),
            s => match status_num(s) {
                Some(n) if r.status == n => Ok(()),
                Some(n) => Err(format!("status {:#x}, want {n}", r.status)),
                None => Ok(()),
            },
        }
    };
    let res = match compare {
        "echo_only" => return untouched(&r),
        "see note" => Ok(()),
        "status" | "status_nonzero" => status_ok(),
        "status+hex" | "exact" => status_ok()
            .and_then(|_| match_hex(&r.reply, &hex(reply["hex"].as_str().unwrap_or(""), false))),
        "fields" => status_ok().and_then(|_| match_fields(&r.reply, &reply["fields"])),
        "layout" => match l2_stat_expect(id) {
            Some(n) if r.status == n && r.reply[..4] == n.to_le_bytes() => Ok(()),
            Some(n) => Err(format!("status {}, want {n}", r.status)),
            None if SCALAR.contains(&op) => (r.written() == 4
                && r.reply[..4] == r.status.to_le_bytes())
            .then_some(())
            .ok_or("not a 4-byte scalar reply".to_string()),
            None => return Res::Skip("shape only"),
        },
        _ => return Res::Skip("compare mode not replayed"),
    };
    // A frame the call must have put on air (as built by the sidecar: TX_RAW).
    let res = res.and_then(|_| match v["expect_onair"].as_str() {
        Some(h) if op == cmd::L2_TX_FRAME => {
            let want = bytes(h);
            let tx: Vec<Vec<u8>> = rig
                .sink
                .0
                .lock()
                .unwrap()
                .iter()
                .filter(|a| a[0] == 0x1C)
                .map(|a| a[2..].to_vec())
                .collect();
            (tx == vec![want.clone()])
                .then_some(())
                .ok_or(format!("on air {tx:02x?}, want {want:02x?}"))
        }
        _ => Ok(()),
    });
    match res {
        Ok(()) => Res::Pass,
        Err(e) => Res::Fail(e),
    }
}

/// A void call or an opcode without a case: status and reply area untouched.
fn untouched(r: &Out) -> Res {
    if r.status == STALE && r.written() == 0 {
        Res::Pass
    } else {
        Res::Fail(format!(
            "status {:#x}, {} reply bytes written; want both untouched",
            r.status,
            r.written()
        ))
    }
}

#[test]
fn the_shared_flexapi_vectors_hold() {
    let doc: Value = serde_json::from_str(VECTORS).expect("vectors JSON");
    assert_eq!(doc["schema"], 1);
    let vectors = doc["vectors"].as_array().unwrap();
    let (mut pass, mut skip, mut fails) = (0, BTreeMap::<&str, usize>::new(), Vec::new());
    let mut sides = BTreeMap::<Side, usize>::new();
    for v in vectors {
        let s = match side(v) {
            Ok(s) => s,
            Err(e) => {
                fails.push(format!(
                    "{}: cannot classify by side ({e}); teach side() about it",
                    v["id"].as_str().unwrap_or("?")
                ));
                continue;
            }
        };
        *sides.entry(s).or_default() += 1;
        let res = match s {
            Side::Mailbox => run(v),
            Side::Client => Res::Skip("client-side (no mailbox exchange): flxapi32's tests"),
            Side::Shape => Res::Skip("shape or rule, nothing to replay"),
        };
        match res {
            Res::Pass => pass += 1,
            Res::Skip(why) => *skip.entry(why).or_default() += 1,
            Res::Fail(e) => fails.push(format!(
                "{} [{}]: {e}",
                v["id"].as_str().unwrap(),
                v["provenance"]["grade"].as_str().unwrap_or("?")
            )),
        }
    }
    println!(
        "flexapi vectors: {} total, {pass} pass, {} fail",
        vectors.len(),
        fails.len()
    );
    println!("  by side: {sides:?}");
    for (why, n) in &skip {
        println!("  skipped {n}: {why}");
    }
    assert!(fails.is_empty(), "failing vectors:\n{}", fails.join("\n"));
    assert!(
        pass >= 100,
        "only {pass} vectors replayed; did the harness lose coverage?"
    );
}

/// Deliberate deviations from the measured 2002 session (compatibility.md).
const DEVIATIONS_2002: &[(&str, &str)] = &[
    (
        "measured2002.cdrv_15_0_0",
        "the original crashes on cdrv for channel 15; FluxNet answers it like an unbound channel",
    ),
    (
        "measured2002.ax_init_after",
        "after that crash the original answers nothing; FluxNet keeps serving",
    ),
    (
        "measured2002.cfg_info_0",
        "FluxNet ports carry no driver configuration text (the original's AXIP driver: its peer address)",
    ),
];

/// The traffic of the measured session between two calls, as core pushes.
fn traffic_2002(rig: &Rig, name: &str) {
    let frames = |s: u32, r: u32| {
        let mut b = vec![push::CH_FRAMES, 0];
        b.extend(s.to_le_bytes());
        b.extend(r.to_le_bytes());
        rig.push(&b);
    };
    match name {
        // a UI from N0NOD to N0PAX-5: N0NOD and its next hop enter the heard list
        "l2_report_mh_0_fill_aa" => {
            let mut b = vec![push::RX_FRAME, 0];
            b.extend(addr("N0PAX", 5, true, false));
            b.extend(addr("N0NOD", 0, false, true));
            b.extend([0x03, 0xF0, b'x']);
            rig.push(&b);
        }
        // the channel's frame counts as the session left them
        "get_stat_0_0_after" => frames(5, 5),
        "get_stat_0_0_after_tx2" => frames(7, 5),
        "get_stat_0_0_after_rx4" => frames(7, 9),
        // a second station heard on channel 0 since
        "l2_stat_0x21_ch0_heard" => {
            let mut b = vec![push::RX_FRAME, 0];
            b.extend(addr("N0PAX", 5, true, false));
            b.extend(addr("N0ABC", 0, false, true));
            b.extend([0x03, 0xF0, b'y']);
            rig.push(&b);
        }
        _ => {}
    }
}

/// The measured 2002 session (NT profile, the original's texts), call by call
/// in the order it was measured: every vector passes or is a listed deviation.
#[test]
fn the_2002_session_replays() {
    let doc: Value = serde_json::from_str(VECTORS).expect("vectors JSON");
    let rig_state: SharedState = Arc::new(Mutex::new(Default::default()));
    {
        let mut st = rig_state.lock().unwrap();
        st.legacy = false;
        st.original_strings = true;
    }
    let sink = Sink::default();
    let mut core = BridgedCore::new(Arc::new(sink.clone()), rig_state.clone());
    core.ready_wait = Duration::from_millis(10);
    let mut rig = Rig {
        core,
        sink,
        state: rig_state,
        mb: vec![0u8; MAILBOX_SIZE],
    };
    // the session's station: channel 0 an AXIP channel (no CSMA)
    rig.push(&[push::CH_STATE, 0, 0x08]);
    rig.push(b"\x85\x00AXIP UDP\0");
    rig.push(&[push::READY]);

    let (mut pass, mut dev, mut fails) = (0, Vec::new(), Vec::new());
    for v in doc["vectors"].as_array().unwrap() {
        let id = v["id"].as_str().unwrap();
        if !id.starts_with("measured2002.") || v["kind"] != "request_reply" {
            continue;
        }
        if let Some((_, why)) = DEVIATIONS_2002.iter().find(|(d, _)| *d == id) {
            dev.push(format!("{id}: {why}"));
            continue;
        }
        let name = id.trim_start_matches("measured2002.");
        traffic_2002(&rig, name);
        let op = opcode(v).unwrap();
        let req = bytes(v["request"]["hex"].as_str().unwrap_or(""));
        let r = rig.call(op, &req);
        let reply = &v["reply"];
        let want_hex = hex(reply["hex"].as_str().unwrap_or(""), false);
        let res = match reply["compare"].as_str().unwrap_or("") {
            _ if !r.echo_ok => Err("echo fields / cmd not cleared".to_string()),
            // the status is not written; the reply may be
            "echo_only" if want_hex.is_empty() => (r.status == STALE && r.written() == 0)
                .then_some(())
                .ok_or(format!(
                    "status {:#x}, {} bytes written; want untouched",
                    r.status,
                    r.written()
                )),
            "echo_only" => (r.status == STALE)
                .then_some(())
                .ok_or(format!("status {:#x}, want untouched", r.status))
                .and_then(|_| match_hex(&r.reply, &want_hex)),
            "hex+status_nonzero" => (r.status != 0 && r.status != STALE)
                .then_some(())
                .ok_or(format!("status {:#x}, want nonzero", r.status))
                .and_then(|_| match_hex(&r.reply, &want_hex)),
            "status+hex" => match status_num(&reply["status"]) {
                Some(n) if r.status != n => Err(format!("status {:#x}, want {n:#x}", r.status)),
                _ => match_hex(&r.reply, &want_hex),
            },
            m => Err(format!("compare mode {m:?} not handled")),
        };
        // build_frame: FluxNet zero-fills the whole 96-byte descriptor, the
        // original writes only the fields it sets (deviation, compatibility.md)
        let res = res.and_then(|_| match reply["written_bytes"].as_u64() {
            _ if op == cmd::BUILD_FRAME => Ok(()),
            Some(n) if reply["compare"] != "echo_only" && r.written() != n as usize => {
                Err(format!("{} reply bytes written, want {n}", r.written()))
            }
            _ => Ok(()),
        });
        match res {
            Ok(()) => pass += 1,
            Err(e) => fails.push(format!("{id}: {e}")),
        }
    }
    println!("2002 session: {pass} pass, {} deviations:", dev.len());
    for d in &dev {
        println!("  {d}");
    }
    assert!(
        fails.is_empty(),
        "failing 2002 vectors:\n{}",
        fails.join("\n")
    );
    assert!(pass >= 150, "only {pass} replayed");
}
