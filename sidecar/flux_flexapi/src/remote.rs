//! [`RemoteCore`] — a [`CoreClient`] that bridges to the FluxNet Elixir core over
//! a local TCP socket, replacing the in-process [`MockCore`] with the real stack.
//!
//! ## Bridge wire protocol (sidecar ⇄ core)
//!
//! Each message is length-prefixed: `[u32 len][body]` (little-endian `len` =
//! body length). A **request** body is `[u8 op][payload]`; a **reply** body is
//! `[u8 status][payload]` with `status` 0 = ok, nonzero = error. The ops are
//! FluxNet-native (connect/send/poll/state) — the FlexNet command decoding stays
//! on the Rust side (`dispatch`), so the Elixir core sees a clean interface.
//!
//! The 96-byte FRAME descriptor is opaque to the app; the shim gives it its own
//! layout — `[u8 pid][NUL-terminated path]` — so `init_qso`/`tx_frame` can recover
//! the destination the app passed to `build_frame`. (The real FlexNet descriptor
//! layout is a documented RE gap; apps that read descriptor fields directly are
//! not yet served.)

use std::io::{Error, ErrorKind, Read, Result, Write};
use std::net::TcpStream;

use crate::core::CoreClient;
use crate::protocol::FRAME_DESC_LEN;

/// Bridge op codes (FluxNet-native).
mod op {
    pub const INIT: u8 = 0x01;
    pub const EXIT: u8 = 0x02;
    pub const CONNECT: u8 = 0x10;
    pub const SEND: u8 = 0x11;
    pub const SEND_UI: u8 = 0x12;
    pub const POLL_RX: u8 = 0x13;
    // 0x14 DISCONNECT reserved (wired once CoreClient gains an explicit teardown).
    pub const CH_STATE: u8 = 0x15;
    pub const CH_ACTIVE: u8 = 0x16;
    pub const MONITOR_SET: u8 = 0x17;
    pub const MONITOR_POLL: u8 = 0x18;
}

const STATUS_OK: u8 = 0;

/// Default PID the shim stamps on UI frames it can't otherwise attribute.
const DEFAULT_PID: u8 = 0xF0;

pub struct RemoteCore {
    stream: TcpStream,
}

impl RemoteCore {
    /// Connect to the FluxNet core gateway at `addr` (e.g. `"127.0.0.1:8730"`).
    pub fn connect(addr: &str) -> Result<Self> {
        Ok(Self {
            stream: TcpStream::connect(addr)?,
        })
    }

    /// One request/reply round-trip. Returns `(status, reply_payload)`.
    fn call(&mut self, op: u8, payload: &[u8]) -> Result<(u8, Vec<u8>)> {
        let mut body = Vec::with_capacity(1 + payload.len());
        body.push(op);
        body.extend_from_slice(payload);
        self.stream.write_all(&(body.len() as u32).to_le_bytes())?;
        self.stream.write_all(&body)?;

        let mut len = [0u8; 4];
        self.stream.read_exact(&mut len)?;
        let mut reply = vec![0u8; u32::from_le_bytes(len) as usize];
        self.stream.read_exact(&mut reply)?;
        match reply.split_first() {
            Some((&status, rest)) => Ok((status, rest.to_vec())),
            None => Err(Error::new(ErrorKind::InvalidData, "empty reply")),
        }
    }

    /// Call, logging and swallowing transport errors into a default reply so a
    /// core hiccup degrades a single API call rather than crashing the shim.
    fn call_or(&mut self, op: u8, payload: &[u8], default: (u8, Vec<u8>)) -> (u8, Vec<u8>) {
        self.call(op, payload).unwrap_or_else(|e| {
            eprintln!("flux_flexapi: core op {op:#04x} failed: {e}");
            default
        })
    }
}

// --- FRAME descriptor packing (the shim's own opaque layout) -----------------
fn pack_frame(pid: u8, path: &str) -> [u8; FRAME_DESC_LEN] {
    let mut d = [0u8; FRAME_DESC_LEN];
    d[0] = pid;
    let p = path.as_bytes();
    let n = p.len().min(FRAME_DESC_LEN - 2); // leave a NUL terminator
    d[1..1 + n].copy_from_slice(&p[..n]);
    d
}

fn unpack_frame(desc: &[u8]) -> (u8, String) {
    let pid = desc.first().copied().unwrap_or(DEFAULT_PID);
    let tail = desc.get(1..).unwrap_or(&[]);
    let end = tail.iter().position(|&b| b == 0).unwrap_or(tail.len());
    (pid, String::from_utf8_lossy(&tail[..end]).into_owned())
}

fn cstr(s: &str) -> Vec<u8> {
    let mut v = s.as_bytes().to_vec();
    v.push(0);
    v
}

fn u16_le(v: &[u8]) -> u16 {
    u16::from_le_bytes([
        v.first().copied().unwrap_or(0),
        v.get(1).copied().unwrap_or(0),
    ])
}

impl CoreClient for RemoteCore {
    fn ax_init(&mut self) -> u8 {
        let (status, _) = self.call_or(op::INIT, &[], (1, vec![]));
        (status == STATUS_OK) as u8
    }

    fn ax_exit(&mut self) {
        let _ = self.call(op::EXIT, &[]);
    }

    fn build_frame(&mut self, path: &str) -> [u8; FRAME_DESC_LEN] {
        // Local — the shim owns the descriptor format; no core round-trip.
        pack_frame(DEFAULT_PID, path)
    }

    fn init_qso(&mut self, desc: &[u8], _mode: u8) -> u16 {
        let (_pid, path) = unpack_frame(desc);
        let (status, data) = self.call_or(op::CONNECT, &cstr(&path), (1, vec![]));
        if status == STATUS_OK {
            u16_le(&data)
        } else {
            0
        }
    }

    fn bef(&mut self, _func: u8, _val: u16) {
        // The connect is initiated by init_qso; bef is the client's "execute" ack.
    }

    fn ialloc(&mut self, _qso: u16, _len: u16) -> bool {
        true // buffer reservation is a kernel-local detail the bridge doesn't need
    }

    fn send_frame(&mut self, qso: u16, frame: &[u8]) {
        let mut p = qso.to_le_bytes().to_vec();
        p.extend_from_slice(frame);
        let _ = self.call(op::SEND, &p);
    }

    fn tx_frame(&mut self, desc: &[u8], payload: &[u8]) -> bool {
        let (pid, path) = unpack_frame(desc);
        let mut p = cstr(&path);
        p.push(pid);
        p.extend_from_slice(payload);
        let (status, _) = self.call_or(op::SEND_UI, &p, (1, vec![]));
        status == STATUS_OK
    }

    fn puts(&mut self, qso: u16, s: &[u8]) {
        self.send_frame(qso, s);
    }

    fn get_i(&mut self, qso: u16) -> Option<Vec<u8>> {
        let (status, data) = self.call_or(op::POLL_RX, &qso.to_le_bytes(), (1, vec![]));
        if status == STATUS_OK && !data.is_empty() {
            Some(data)
        } else {
            None
        }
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

    fn stat(&mut self, _func: u8, _val: u16) -> u16 {
        0
    }

    fn ch_state(&mut self, chan: u8) -> u8 {
        let (_s, data) = self.call_or(op::CH_STATE, &[chan], (1, vec![0]));
        data.first().copied().unwrap_or(0)
    }

    fn ch_active(&mut self, chan: u8) -> u8 {
        let (_s, data) = self.call_or(op::CH_ACTIVE, &[chan], (1, vec![0]));
        data.first().copied().unwrap_or(0)
    }

    fn get_ident(&mut self, _chan: u8) -> [u8; 20] {
        [0u8; 20]
    }

    fn set_monitor(&mut self, _cfg: &[u8]) -> bool {
        let (status, _) = self.call_or(op::MONITOR_SET, &[1], (1, vec![]));
        status == STATUS_OK
    }

    fn get_monitor(&mut self) -> Vec<u8> {
        self.call_or(op::MONITOR_POLL, &[], (1, vec![])).1
    }

    fn clr_monitor(&mut self) {
        let _ = self.call(op::MONITOR_SET, &[0]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    /// A tiny in-process server that answers a fixed number of requests with a
    /// canned handler `(op, payload) -> (status, reply_payload)`.
    fn mock_core<F>(handler: F, requests: usize) -> String
    where
        F: Fn(u8, &[u8]) -> (u8, Vec<u8>) + Send + 'static,
    {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        thread::spawn(move || {
            let (mut sock, _) = listener.accept().unwrap();
            for _ in 0..requests {
                let mut len = [0u8; 4];
                if sock.read_exact(&mut len).is_err() {
                    return;
                }
                let mut body = vec![0u8; u32::from_le_bytes(len) as usize];
                sock.read_exact(&mut body).unwrap();
                let (status, payload) = handler(body[0], &body[1..]);
                let mut reply = vec![status];
                reply.extend_from_slice(&payload);
                sock.write_all(&(reply.len() as u32).to_le_bytes()).unwrap();
                sock.write_all(&reply).unwrap();
            }
        });
        addr
    }

    #[test]
    fn ax_init_round_trips() {
        let addr = mock_core(|op, _| assert_eq_op(op, op::INIT), 1);
        let mut core = RemoteCore::connect(&addr).unwrap();
        assert_eq!(core.ax_init(), 1);
    }

    #[test]
    fn connect_returns_qso_from_core() {
        let addr = mock_core(
            |op, payload| {
                assert_eq!(op, op::CONNECT);
                assert_eq!(payload, b"DB0ABC\0");
                (STATUS_OK, 42u16.to_le_bytes().to_vec())
            },
            1,
        );
        let mut core = RemoteCore::connect(&addr).unwrap();
        let desc = pack_frame(0xF0, "DB0ABC");
        assert_eq!(core.init_qso(&desc, 1), 42);
    }

    #[test]
    fn send_frame_carries_qso_and_bytes() {
        let addr = mock_core(
            |op, payload| {
                assert_eq!(op, op::SEND);
                assert_eq!(u16_le(payload), 7);
                assert_eq!(&payload[2..], b"hi");
                (STATUS_OK, vec![])
            },
            1,
        );
        let mut core = RemoteCore::connect(&addr).unwrap();
        core.send_frame(7, b"hi");
    }

    #[test]
    fn poll_rx_none_when_empty() {
        let addr = mock_core(|_, _| (STATUS_OK, vec![]), 2);
        let mut core = RemoteCore::connect(&addr).unwrap();
        assert_eq!(core.get_i(1), None);
        // and Some when the core has bytes
        let addr2 = mock_core(|_, _| (STATUS_OK, b"data".to_vec()), 1);
        let mut core2 = RemoteCore::connect(&addr2).unwrap();
        assert_eq!(core2.get_i(1), Some(b"data".to_vec()));
    }

    fn assert_eq_op(op: u8, want: u8) -> (u8, Vec<u8>) {
        assert_eq!(op, want);
        (STATUS_OK, vec![])
    }
}
