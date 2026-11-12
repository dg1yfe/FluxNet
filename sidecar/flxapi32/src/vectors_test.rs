//! The shared FlexNet API test vectors, driven through the shim's **real exports**.
//!
//! Source: the exported FlexNet-API vector set, synced into FluxNet's **shared**
//! `test/vectors/flexapi-vectors.json` by `test/vectors/sync-flexapi-vectors.sh`.
//! The server's tests (`flux_flexapi`, `flux_channel`) read the same file.
//! `test/vectors/flexapi-vectors.source` records its commit and SHA-256, which
//! [`fixture_is_the_recorded_copy`] checks.
//!
//! For every mailbox vector with an export the shim implements:
//! 1. The export's arguments are decoded from the vector's **request bytes** (per
//!    the request layout of that export).
//! 2. The export is called against [`mailbox::test_server`], which runs the real
//!    `transact` and answers with the vector's **reply** (status + bytes).
//! 3. **Request encoding:** the bytes the export passed to the mailbox must equal
//!    the vector's request, zero-padded (the format: "missing trailing bytes are 0").
//! 4. **Reply decoding:** the export's result must match the reply per the
//!    export's documented shape (scalar width, the pointer record and its client
//!    post-processing, out buffer).
//!
//! `sequence` vectors are run step by step. `record_layout`, `layout` and `rule`
//! vectors describe the server or the wire, not the client, so they are skipped,
//! except `mailbox.layout`, which pins the shim's mailbox offsets.

use super::*;
use crate::mailbox::test_server;
use serde_json::Value;
use std::ffi::CString;

const FIXTURE: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../test/vectors/flexapi-vectors.json"
));
const SOURCE: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../test/vectors/flexapi-vectors.source"
));

/// Hex tokens to bytes; `cc` (a byte the kernel did not write) is kept as 0xCC.
/// `None` if any token is not a hex byte (text placeholders).
fn hex(s: &str) -> Option<Vec<u8>> {
    s.split_whitespace()
        .map(|t| u8::from_str_radix(t, 16).ok().filter(|_| t.len() == 2))
        .collect()
}

/// What the scripted server does for the vector's opcode.
#[derive(Clone)]
enum Answer {
    /// Write `status` and the reply bytes.
    Reply(u32, Vec<u8>),
    /// A void / "no case" opcode: echo only, status left alone.
    NoCase,
}

/// The vector's reply as an [`Answer`]. `None` = not machine-checkable.
fn answer(v: &Value) -> Option<Answer> {
    let r = v.get("reply")?;
    let bytes = r
        .get("hex")
        .and_then(Value::as_str)
        .map(hex)
        .unwrap_or(Some(Vec::new()))?;
    match r.get("status") {
        None => Some(Answer::NoCase),
        Some(Value::Number(n)) => Some(Answer::Reply(n.as_u64()? as u32, bytes)),
        Some(Value::String(s)) => {
            let s = s.to_ascii_lowercase();
            if s.contains("unchanged") || s.contains("no reply") {
                Some(Answer::NoCase)
            } else if let Some(n) = s
                .split(|c: char| !c.is_ascii_digit())
                .next()
                .filter(|d| !d.is_empty())
                .and_then(|d| d.parse::<u32>().ok())
            {
                Some(Answer::Reply(n, bytes))
            } else if s.contains("nonzero") || s.contains("qso") || s.contains("ok") {
                // A pointer or a qso: any nonzero status; for scalar returns use the
                // value the reply carries.
                let v = bytes
                    .get(..4)
                    .map(|b| u32::from_le_bytes(b.try_into().unwrap()))
                    .filter(|&x| x != 0)
                    .unwrap_or(1);
                Some(Answer::Reply(v, bytes))
            } else {
                None
            }
        }
        _ => None,
    }
}

/// What an export returned, for the reply check.
#[derive(Debug, PartialEq)]
enum Outcome {
    Scalar(u32),
    /// A pointer return: `None` = NULL, else the bytes it points at (n) + its address.
    Ptr(Option<(Vec<u8>, usize)>),
    /// The caller's out buffer after the call.
    Buf(Vec<u8>),
    Unit,
}

fn u16at(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([b[o], b[o + 1]])
}
fn cstr_at(b: &[u8], o: usize) -> CString {
    let end = b[o..]
        .iter()
        .position(|&c| c == 0)
        .map(|e| o + e)
        .unwrap_or(b.len());
    CString::new(&b[o..end]).unwrap()
}
/// The two NUL-terminated strings of a `two_strings` request.
fn two_cstrs(b: &[u8]) -> (CString, CString) {
    let a = cstr_at(b, 0);
    let second = a.as_bytes().len() + 1;
    (a, cstr_at(b, second))
}
fn ptr_out(p: *const u8, n: usize) -> Outcome {
    if p.is_null() {
        Outcome::Ptr(None)
    } else {
        let v = unsafe { std::slice::from_raw_parts(p, n) }.to_vec();
        Outcome::Ptr(Some((v, p as usize)))
    }
}
fn pad(b: &[u8], n: usize) -> Vec<u8> {
    let mut v = b.to_vec();
    v.resize(n.max(v.len()), 0);
    v
}

/// Call `export` with arguments decoded from request bytes `q`. `None` = the
/// export is not driven by this test (composite with host-unsafe pointers, or not
/// a shim export).
fn drive(export: &str, q: &[u8]) -> Option<Outcome> {
    let q = pad(q, 600);
    let o = match export {
        "ax_init" => Outcome::Scalar(ax_init()),
        "ax_exit" => {
            ax_exit();
            Outcome::Unit
        }
        "l2_version" => {
            let p = l2_version();
            Outcome::Ptr(Some((unsafe { cbytes(p, 128) }, p as usize)))
        }
        "check_node" => Outcome::Scalar(check_node() as u32),
        "build_frame" => {
            let (a, b) = two_cstrs(&q);
            let mut out = [0xEEu8; FRAME_LEN];
            build_frame(out.as_mut_ptr(), a.as_ptr() as _, b.as_ptr() as _);
            Outcome::Buf(out.to_vec())
        }
        "l2_init_qso" => Outcome::Scalar(l2_init_qso(q.as_ptr(), q[96]) as u32),
        "l2_get_qnum" => Outcome::Scalar(l2_get_qnum(q.as_ptr()) as u32),
        "l2_bef" => {
            l2_bef(q[0], u16at(&q, 1));
            Outcome::Unit
        }
        "l2_stat" => Outcome::Scalar(l2_stat(q[0], u16at(&q, 1)) as u32),
        "l2_resp_dm" => {
            l2_resp_dm(q.as_ptr());
            Outcome::Unit
        }
        "l2_check_path" => {
            let (a, b) = two_cstrs(&q);
            Outcome::Scalar(l2_check_path(a.as_ptr() as _, b.as_ptr() as _) as u32)
        }
        "l2_ialloc" => Outcome::Scalar(l2_ialloc(u16at(&q, 0), u16at(&q, 2)) as u32),
        "l2_send_frame" => {
            l2_send_frame(u16at(&q, 0), q[2..].as_ptr());
            Outcome::Unit
        }
        "l2_send_char" => {
            l2_send_char(u16at(&q, 0), q[2]);
            Outcome::Unit
        }
        "l2_puts" => {
            let s = cstr_at(&q, 2);
            l2_puts(u16at(&q, 0), s.as_ptr() as _);
            Outcome::Unit
        }
        "l2_set_pid" => {
            l2_set_pid(u16at(&q, 0), q[2]);
            Outcome::Unit
        }
        "l2_get_i" => ptr_out(l2_get_i(u16at(&q, 0)), 320),
        "l2_get_f" => ptr_out(l2_get_f(u16at(&q, 0)), FRAME_LEN),
        "l2_get_sabm" => {
            let s = cstr_at(&q, 0);
            Outcome::Scalar(l2_get_sabm(s.as_ptr() as _) as u32)
        }
        "l2_get_ui" => {
            let s = cstr_at(&q, 0);
            ptr_out(l2_get_ui(s.as_ptr() as _), 0x18C)
        }
        "l2_set_monitor" => Outcome::Scalar(l2_set_monitor(q.as_ptr()) as u32),
        "l2_chk_monitor" => Outcome::Scalar(l2_chk_monitor() as u32),
        "l2_get_monitor" => {
            unsafe { (*MONITOR.0.get()).cached = false };
            ptr_out(l2_get_monitor(), 0x196)
        }
        "l2_ack_monitor" => {
            l2_ack_monitor();
            Outcome::Unit
        }
        "l2_clr_monitor" => {
            l2_clr_monitor();
            Outcome::Unit
        }
        "appl_watchdog" => {
            appl_watchdog(u16at(&q, 0));
            Outcome::Unit
        }
        "ch_active" => Outcome::Scalar(ch_active(q[0]) as u32),
        "ch_state" => Outcome::Scalar(ch_state(q[0]) as u32),
        "get_txdelay" => Outcome::Scalar(get_txdelay(q[0]) as u32),
        "l1_zch" => Outcome::Scalar(l1_zch(q[0]) as u32),
        "chused" => Outcome::Scalar(chused(q[0]) as u32),
        "get_chmode" => Outcome::Scalar(get_chmode(q[0]) as u32),
        "get_chbaud" => Outcome::Scalar(get_chbaud(q[0]) as u32),
        "get_tic" => Outcome::Scalar(get_tic() as u32),
        "get_ident" => ptr_out(get_ident(q[0]), 20),
        "l1_version" => ptr_out(l1_version(q[0]), 20),
        "get_stat" => ptr_out(get_stat(q[0], q[1]), 40),
        "set_chmode" => Outcome::Scalar(set_chmode(q[0], u16at(&q, 1), u16at(&q, 3)) as u32),
        "set_txdelay" => {
            set_txdelay(q[0], q[1]);
            Outcome::Unit
        }
        "calibrate" => {
            calibrate(q[0], q[1]);
            Outcome::Unit
        }
        "l2_set_link" => {
            l2_set_link(u16at(&q, 0), u16at(&q, 2));
            Outcome::Unit
        }
        "set_mc" => {
            set_mc(q.as_ptr());
            Outcome::Unit
        }
        "set_nc" => {
            set_nc(q.as_ptr());
            Outcome::Unit
        }
        _ => return None,
    };
    Some(o)
}

/// Scalar width per export (bytes of the reply the client reads).
fn scalar_width(export: &str) -> usize {
    match export {
        "l2_stat" | "l2_init_qso" | "l2_get_qnum" | "l2_get_sabm" | "get_chmode" | "get_chbaud"
        | "get_tic" | "l2_check_path" => 2,
        _ => 1,
    }
}

/// The client-side result the vector's reply implies (the export's documented shape).
fn expected(export: &str, a: &Answer) -> Option<Outcome> {
    let (st, r) = match a {
        Answer::Reply(st, r) => (*st, pad(r, 0x200)),
        Answer::NoCase => (0, vec![0u8; 0x200]),
    };
    let ok = st != 0;
    Some(match export {
        "ax_init" => Outcome::Scalar(if !ok {
            0
        } else if r[0] != 0 {
            r[0] as u32
        } else {
            1
        }),
        "check_node" | "ch_active" | "ch_state" | "get_txdelay" | "l1_zch" | "chused"
        | "l2_ialloc" | "l2_set_monitor" | "l2_chk_monitor" | "set_chmode" | "l2_stat"
        | "l2_init_qso" | "l2_get_qnum" | "l2_get_sabm" | "get_chmode" | "get_chbaud"
        | "get_tic" | "l2_check_path" => {
            if !ok {
                Outcome::Scalar(0)
            } else if scalar_width(export) == 2 {
                Outcome::Scalar(u16at(&r, 0) as u32)
            } else {
                Outcome::Scalar(r[0] as u32)
            }
        }
        "get_ident" | "l1_version" | "get_stat" => {
            let n = if export == "get_stat" { 40 } else { 20 };
            Outcome::Ptr(ok.then(|| (r[..n].to_vec(), 0)))
        }
        "l2_get_i" => Outcome::Ptr((ok && u16at(&r, 0) != 0).then(|| (r[..320].to_vec(), 0))),
        "l2_get_f" => Outcome::Ptr(ok.then(|| {
            let mut f = r[..FRAME_LEN].to_vec();
            f[0x1e..0x24].fill(0);
            (f, 0)
        })),
        "build_frame" => Outcome::Buf(if ok {
            r[..FRAME_LEN].to_vec()
        } else {
            vec![0xEE; FRAME_LEN]
        }),
        "l2_version" => {
            let s = if ok {
                let e = r[..120].iter().position(|&c| c == 0).unwrap_or(120);
                r[..e].to_vec()
            } else {
                b"FluxNet".to_vec()
            };
            Outcome::Ptr(Some((s, 0)))
        }
        // Records with a client-set pointer: checked in `check_reply`.
        "l2_get_ui" | "l2_get_monitor" => return None,
        _ => Outcome::Unit,
    })
}

/// Compare an outcome with the expectation; pointer addresses are not compared,
/// except for the records whose `+0x20` the client points into itself.
fn check_reply(export: &str, a: &Answer, got: &Outcome) -> Result<(), String> {
    match export {
        "l2_get_monitor" | "l2_get_ui" => {
            let (st, r) = match a {
                Answer::Reply(st, r) => (*st, r.clone()),
                Answer::NoCase => (0, vec![]),
            };
            let n = if export == "l2_get_ui" { 0x18C } else { 0x196 };
            let r = pad(&r, n);
            let empty = export == "l2_get_monitor" && r[..0x28].iter().all(|&b| b == 0);
            match got {
                Outcome::Ptr(None) if st == 0 || empty => Ok(()),
                Outcome::Ptr(Some((v, addr))) if st != 0 && !empty => {
                    let mut want = r[..n].to_vec();
                    let mut len = u16at(&want, 0x1e);
                    if export == "l2_get_monitor" && len > 300 {
                        len = 0;
                        want[0x1e..0x20].fill(0);
                    }
                    if len != 0 {
                        let off = if export == "l2_get_ui" {
                            FRAME_LEN
                        } else {
                            0x28 + 7 * want[0x0e] as usize
                        };
                        let p = (addr + off) as u32;
                        want[0x20..0x24].copy_from_slice(&p.to_le_bytes());
                    }
                    if v == &want {
                        Ok(())
                    } else {
                        Err(format!(
                            "record differs:\n   want {}\n   got  {}",
                            hx(&want),
                            hx(v)
                        ))
                    }
                }
                _ => Err(format!("status {st}: got {got:?}")),
            }
        }
        _ => {
            let want = expected(export, a).ok_or("no expectation")?;
            let same = match (&want, got) {
                (Outcome::Ptr(Some((w, _))), Outcome::Ptr(Some((g, _)))) => w == g,
                (w, g) => w == g,
            };
            if same {
                Ok(())
            } else {
                Err(format!("want {want:?}\n   got  {got:?}"))
            }
        }
    }
}

fn hx(b: &[u8]) -> String {
    b.iter()
        .map(|x| format!("{x:02x}"))
        .collect::<Vec<_>>()
        .join(" ")
}

/// Install a script: `answer` for the vector's opcode, node mode off for the
/// helper `check_node` calls the composite exports make, "no case" for the rest.
fn install(opcode: u8, a: Answer) {
    test_server::install(Box::new(move |cmd, _req| {
        if cmd == opcode {
            match &a {
                Answer::Reply(st, r) => Some((*st, r.clone())),
                Answer::NoCase => None,
            }
        } else if cmd == 0x27 {
            Some((0, vec![0; 4]))
        } else {
            None
        }
    }));
}

/// The request check: the export's bytes for `opcode` == the vector's, zero-padded.
/// `free` lists don't-care offsets.
fn check_request(opcode: u8, want: &[u8], free: &[usize]) -> Result<(), String> {
    let log = test_server::take_log();
    let Some((_, got)) = log.iter().rev().find(|(c, _)| *c == opcode) else {
        return Err(format!("no request with cmd {opcode:#04x} was sent"));
    };
    let n = want.len().max(got.len());
    let (w, g) = (pad(want, n), pad(got, n));
    let bad: Vec<usize> = (0..n)
        .filter(|i| w[*i] != g[*i] && !free.contains(i))
        .collect();
    if bad.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "request differs at {:?}\n   want {}\n   got  {}",
            &bad[..bad.len().min(8)],
            hx(&w[..n.min(128)]),
            hx(&g[..n.min(128)])
        ))
    }
}

fn opcode_of(s: &str) -> Option<u8> {
    u8::from_str_radix(s.trim().trim_start_matches("0x"), 16).ok()
}

#[test]
fn fixture_is_the_recorded_copy() {
    use sha2::{Digest, Sha256};
    let got: String = Sha256::digest(FIXTURE.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let line = SOURCE
        .lines()
        .find(|l| l.starts_with("sha256:"))
        .expect("sha256 line in flexapi-vectors.source");
    // "sha256: <hex>"
    assert_eq!(line.split_whitespace().nth(1), Some(got.as_str()));
}

#[test]
fn mailbox_layout_matches_the_vectors() {
    let doc: Value = serde_json::from_str(FIXTURE).unwrap();
    let lay = doc["vectors"]
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["id"] == "mailbox.layout")
        .expect("mailbox.layout vector");
    let off = |name: &str| {
        lay["fields"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["name"] == name)
            .and_then(|f| f["off"].as_u64())
            .unwrap() as usize
    };
    assert_eq!(off("ready"), mailbox::OFF_READY);
    assert_eq!(off("req_pid"), mailbox::OFF_REQ_ID);
    assert_eq!(off("ack_pid"), mailbox::OFF_ACK_ID);
    assert_eq!(off("cmd"), mailbox::OFF_CMD);
    assert_eq!(off("cmd_echo"), mailbox::OFF_CMD_ECHO);
    assert_eq!(off("status"), mailbox::OFF_STATUS);
    assert_eq!(off("request"), mailbox::REQ_OFF);
    assert_eq!(off("reply"), mailbox::REPLY_OFF);
}

/// Client-side vectors (no mailbox exchange) that a dedicated `#[test]` in this
/// file checks against the shim's own code.
const CLIENT_SIDE_TESTS: &[&str] = &[
    "axr.store_route.rx", // axr_store_route_rx_matches_the_vector
];

#[test]
fn shared_vectors_through_the_exports() {
    let doc: Value = serde_json::from_str(FIXTURE).unwrap();
    let mut checked = 0;
    let mut measured = 0;
    let mut skipped: Vec<String> = Vec::new();
    let mut failures: Vec<String> = Vec::new();

    for v in doc["vectors"].as_array().unwrap() {
        let id = v["id"].as_str().unwrap_or("?").to_string();
        let kind = v["kind"].as_str().unwrap_or("");
        let grade = v["provenance"]["grade"].as_str().unwrap_or("");
        let export = v["export"].as_str().unwrap_or("");
        match kind {
            "request_reply" | "request" => {}
            "sequence" => {
                // No mailbox steps: a client-side computation (the server's
                // harness classifies it as `Side::Client`). It must have its own
                // test here, or it would count as checked without being driven.
                let Some(steps) = v["sequence"].as_array().cloned() else {
                    if CLIENT_SIDE_TESTS.contains(&id.as_str()) {
                        skipped.push(format!("{id} (client-side: dedicated test)"));
                    } else {
                        failures.push(format!(
                            "{id}: client-side sequence without a dedicated test (add one, \
                             then list it in CLIENT_SIDE_TESTS)"
                        ));
                    }
                    continue;
                };
                // Steps through the matching exports, request bytes only.
                let mut ok = true;
                for st in &steps {
                    let (Some(op), Some(q)) = (
                        st["cmd"].as_str().and_then(opcode_of),
                        st["hex"].as_str().and_then(hex),
                    ) else {
                        ok = false;
                        break;
                    };
                    let name = match op {
                        0x08 => "l2_ialloc",
                        0x0a => "l2_send_char",
                        0x09 => "l2_puts",
                        0x19 => "l2_bef",
                        0x17 => "l2_send_frame",
                        _ => {
                            ok = false;
                            break;
                        }
                    };
                    install(op, Answer::Reply(1, vec![1, 0, 0, 0]));
                    drive(name, &q);
                    if let Err(e) = check_request(op, &q, &[]) {
                        failures.push(format!("{id} step {name}: {e}"));
                    }
                }
                if ok {
                    checked += 1;
                } else {
                    skipped.push(format!("{id} (sequence step not driven)"));
                }
                continue;
            }
            _ => {
                skipped.push(format!("{id} ({kind}: server/wire, not client)"));
                continue;
            }
        }
        // l2_tx_frame's request holds a client pointer (+0x20) the host cannot
        // reproduce; its inline encoding is checked with the codec directly.
        if export.starts_with("l2_tx_frame") {
            let Some(q) = v["request"]["hex"].as_str().and_then(hex) else {
                skipped.push(format!("{id} (request not hex)"));
                continue;
            };
            let q = pad(&q, 0x60);
            let len = u16at(&q, desc::LEN) as usize;
            if q.len() < 0x60 + len {
                skipped.push(format!("{id} (request recorded only in part)"));
                continue;
            }
            let payload = q[0x60..0x60 + len].to_vec();
            let got = codec::tx_frame_request(&q[..FRAME_LEN], &payload);
            let n = got.len().max(q.len());
            let free: Vec<usize> = (desc::PTR..desc::PTR + 4).collect();
            let (w, g) = (pad(&q, n), pad(&got, n));
            let bad: Vec<usize> = (0..n)
                .filter(|i| w[*i] != g[*i] && !free.contains(i))
                .collect();
            if bad.is_empty() {
                checked += 1;
                if grade == "measured" {
                    measured += 1;
                }
            } else {
                failures.push(format!("{id}: tx_frame request differs at {bad:?}"));
            }
            continue;
        }
        let Some(op) = v["opcode"].as_str().and_then(opcode_of) else {
            skipped.push(format!("{id} (no single opcode)"));
            continue;
        };
        let Some(q) = v["request"]["hex"]
            .as_str()
            .map(hex)
            .unwrap_or(Some(vec![]))
        else {
            skipped.push(format!("{id} (request not hex)"));
            continue;
        };
        let Some(a) = answer(v) else {
            skipped.push(format!("{id} (reply not machine-checkable)"));
            continue;
        };
        install(op, a.clone());
        let Some(got) = drive(export, &q) else {
            skipped.push(format!("{id} (export {export:?} not driven)"));
            continue;
        };
        let mut errs = Vec::new();
        if let Err(e) = check_request(op, &q, &[]) {
            errs.push(e);
        }
        let reply_checkable = !matches!(
            v["reply"]["compare"].as_str(),
            Some("layout") | Some("width") | Some("see note")
        );
        if reply_checkable {
            if let Err(e) = check_reply(export, &a, &got) {
                errs.push(format!("reply: {e}"));
            }
        }
        if errs.is_empty() {
            checked += 1;
            if grade == "measured" {
                measured += 1;
            }
        } else {
            failures.push(format!("{id} [{grade}]: {}", errs.join("; ")));
        }
    }
    test_server::uninstall();
    eprintln!(
        "flexapi vectors: {checked} checked ({measured} measured), {} skipped, {} failed",
        skipped.len(),
        failures.len()
    );
    for s in &skipped {
        eprintln!("  skip {s}");
    }
    assert!(
        failures.is_empty(),
        "{} vector(s) failed:\n{}",
        failures.len(),
        failures.join("\n")
    );
    assert!(checked >= 150, "only {checked} vectors checked");
}

/// The 7-byte internal form of a callsign text ("N0ABC-3"), or a port
/// ("port 0 (…)") as the 7 bytes `[port, 0, 0, 0, 0, 0, 0]`.
fn call7(s: &str) -> [u8; 7] {
    if let Some(rest) = s.strip_prefix("port ") {
        let p: u8 = rest.split_whitespace().next().unwrap().parse().unwrap();
        return [p, 0, 0, 0, 0, 0, 0];
    }
    let (name, ssid) = match s.split_once('-') {
        Some((n, x)) => (n, x.parse::<u8>().unwrap()),
        None => (s, 0),
    };
    let mut o = [b' '; 7];
    o[..name.len()].copy_from_slice(name.as_bytes());
    o[6] = 0x30 | ssid;
    o
}

fn vector<'a>(doc: &'a Value, id: &str) -> &'a Value {
    doc["vectors"]
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["id"] == id)
        .unwrap_or_else(|| panic!("vector {id}"))
}

/// `axr.region_layout`: the route region and record offsets `axr.rs` uses.
#[test]
fn axr_region_layout_matches_the_vectors() {
    let doc: Value = serde_json::from_str(FIXTURE).unwrap();
    let v = vector(&doc, "axr.region_layout");
    let off = |key: &str, starts: &str| {
        v[key]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["name"].as_str().unwrap().starts_with(starts))
            .and_then(|f| f["off"].as_u64())
            .unwrap_or_else(|| panic!("{key} {starts}")) as usize
    };
    assert_eq!(off("fields", "change counter"), axr::OFF_CHANGE);
    assert_eq!(off("fields", "count"), axr::OFF_COUNT);
    assert_eq!(off("fields", "record 0"), axr::HEADER_LEN);
    let rec0 = v["fields"]
        .as_array()
        .unwrap()
        .iter()
        .find(|f| f["name"] == "record 0")
        .unwrap();
    assert_eq!(rec0["len"].as_u64(), Some(axr::REC_LEN as u64));
    assert_eq!(off("record_fields", "neighbour"), axr::R_NB);
    assert_eq!(
        off("record_fields", "volatile change counter"),
        axr::R_CHANGED
    );
    assert_eq!(off("record_fields", "per-route 0/1 flag"), axr::R_HOP);
    assert_eq!(off("record_fields", "u32 Unix time"), axr::R_TIME);
    assert_eq!(off("record_fields", "UI handle"), axr::R_THND);
    assert_eq!(off("record_fields", "type"), axr::R_TYPE);
}

/// `axr.store_route.rx`: `axr_store_route(rx_desc, 1, learned, 0)` stores exactly
/// the expected edges.
#[test]
fn axr_store_route_rx_matches_the_vector() {
    let doc: Value = serde_json::from_str(FIXTURE).unwrap();
    let v = vector(&doc, "axr.store_route.rx");
    let desc = pad(
        &hex(v["request"]["hex"].as_str().unwrap()).unwrap(),
        FRAME_LEN,
    );
    let mut region = vec![0u8; axr::HEADER_LEN + 8 * axr::REC_LEN];
    axr::store_route(&mut region, &desc, 1, axr::LEARNED, 0, false, 1234);
    let want = v["expect_store_entry"].as_array().unwrap();
    assert_eq!(axr::count(&region) as usize, want.len());
    for e in want {
        let dest = call7(e["dest"].as_str().unwrap());
        let nb = call7(e["nb"].as_str().unwrap());
        let r = axr::find_exact(&region, &dest).unwrap_or_else(|| panic!("{}", e["dest"]));
        assert_eq!(
            &region[r + axr::R_NB..r + axr::R_NB + 7],
            &nb,
            "{}",
            e["dest"]
        );
        assert_eq!(region[r + axr::R_TYPE] as u64, e["type"].as_u64().unwrap());
        // hop 0 on a new record: flag byte 0.
        assert_eq!(region[r + axr::R_HOP], 0);
    }
}

/// `nodpl`: asks the server (0x2E) for every selector but 0x5A2, which only
/// sets the service flag; NULL when the server has no record.
#[test]
fn nodpl_asks_the_server_except_for_the_service_selector() {
    test_server::install(Box::new(|cmd, _req| match cmd {
        0x2E => Some((0, vec![])),
        _ => None,
    }));
    assert!(nodpl(0).is_null(), "no node work: NULL");
    assert!(nodpl(0xEA).is_null());
    assert!(nodpl(0x5A2).is_null());
    let log = test_server::take_log();
    assert_eq!(
        log.iter()
            .map(|(c, r)| (*c, r[..2].to_vec()))
            .collect::<Vec<_>>(),
        vec![(0x2E, vec![0, 0]), (0x2E, vec![0xEA, 0])],
        "0x5A2 sends nothing"
    );
    // a record: the pointer to it
    test_server::install(Box::new(|cmd, _req| {
        (cmd == 0x2E).then(|| (1, vec![7u8; 396]))
    }));
    let p = nodpl(0);
    assert!(!p.is_null());
    assert_eq!(unsafe { *p.add(395) }, 7);
    test_server::uninstall();
}
