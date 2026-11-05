//! The shared FlexNet-API vectors (`test/vectors/flexapi-vectors.json`, synced
//! from the analysis repo, see `flexapi-vectors.source`) run against the
//! sidecar's mailbox server: every request goes through `serve_request` on a
//! real 1224-byte mailbox, as a client would send it.
//!
//! Grade-aware: a failing `disasm` or `measured` vector is a test failure (or a
//! vector to report as wrong). Vectors that cannot be replayed without the
//! original's session (QSO numbers, link states and traffic of the oracle run)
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
    /// Reply bytes written (the area was pre-filled with 0xCC, as the oracle did).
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

fn run(v: &Value) -> Res {
    let id = v["id"].as_str().unwrap();
    let kind = v["kind"].as_str().unwrap();
    let grade = v["provenance"]["grade"].as_str().unwrap_or("");
    let reply = &v["reply"];
    let compare = reply["compare"].as_str().unwrap_or("");
    match kind {
        "layout" | "rule" => return Res::Skip("shape or rule, nothing to replay"),
        "record_layout" => return run_record_layout(v),
        "sequence" => return run_sequence(v),
        _ => {}
    }
    let Some(op) = opcode(v) else {
        return Res::Skip("no single opcode");
    };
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

    // Measured vectors come from one oracle session (its QSO numbers, link
    // states, traffic, driver). Only what does not depend on that is replayed.
    if grade == "measured" && id.starts_with("measured.") {
        // The oracle ran the 2000 kernel, whose table ends at 0x36 and has no
        // 0x2e/0x2f; FluxNet serves the 2002 cases there (no 2000 client
        // calls them: the 2000 Flxapi32 has no such exports).
        if op > 0x36 || op == 0x2e || op == 0x2f {
            return Res::Skip("2000-build 'no case' for a 2002-only opcode FluxNet serves");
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
            // build_frame: the live fields only. The 2000 FLEXCTL leaves dead
            // bytes behind (a consumed port token at +0x28 with digi count 0,
            // +0x12, and stray bytes past the digis); a descriptor's bytes beyond
            // +0x11 and the counted digis are don't-care (schema conventions).
            _ if op == cmd::BUILD_FRAME => {
                let mut want = hex(reply["hex"].as_str().unwrap_or(""), true);
                let live = 0x28 + 7 * want.get(0x0e).copied().flatten().unwrap_or(0) as usize;
                for (i, w) in want.iter_mut().enumerate() {
                    if (0x12..0x28).contains(&i) || i >= live {
                        *w = None;
                    }
                }
                match match_hex(&r.reply, &want) {
                    Ok(()) => Res::Pass,
                    Err(e) => Res::Fail(e),
                }
            }
            _ => Res::Skip("state of the oracle session (or its driver/version text)"),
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
    for v in vectors {
        match run(v) {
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
    for (why, n) in &skip {
        println!("  skipped {n}: {why}");
    }
    assert!(fails.is_empty(), "failing vectors:\n{}", fails.join("\n"));
    assert!(
        pass >= 100,
        "only {pass} vectors replayed; did the harness lose coverage?"
    );
}
