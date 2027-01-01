//! FluxNet native primitives.
//!
//! Pure, hot, non-blocking functions exposed to the BEAM as NIFs (ADR-0011 /
//! FD-4). Held bit-exact to the golden vectors in `test/vectors/`. Each function
//! is a direct port of the verified executable spec (the FlexNet oracle's
//! `reference.py`), which was validated against the original binaries.

use rustler::{Binary, Encoder, Env, OwnedBinary, Term};
use std::sync::OnceLock;

// --- helper: build an Erlang binary term from bytes ---------------------------
fn to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> Binary<'a> {
    let mut bin = OwnedBinary::new(bytes.len()).expect("alloc");
    bin.as_mut_slice().copy_from_slice(bytes);
    bin.release(env)
}

// =============================================================================
// 1. AX.25 FCS — CRC-16/X-25
//    reflected poly 0x8408, init 0xFFFF, xorout 0xFFFF, residual 0xF0B8.
// =============================================================================
fn crc16_x25_calc(data: &[u8]) -> u16 {
    let mut crc: u16 = 0xFFFF;
    for &b in data {
        crc ^= b as u16;
        for _ in 0..8 {
            if crc & 1 != 0 {
                crc = (crc >> 1) ^ 0x8408;
            } else {
                crc >>= 1;
            }
        }
    }
    !crc // xorout 0xFFFF == bitwise NOT over u16
}

#[rustler::nif]
fn crc16_x25(data: Binary) -> u16 {
    crc16_x25_calc(data.as_slice())
}

// =============================================================================
// 2. FlexNet internal 7-byte callsign codec
//    [0..5] = 6 UC ASCII space-padded; [6] = 0x30 | (ssid & 0x0F)
// =============================================================================
fn build_call_calc(s: &str) -> [u8; 7] {
    let chars: Vec<char> = s.chars().collect();
    let mut out = [0x20u8; 7]; // space-initialised; padding falls through
    let mut i = 0usize; // source index (may not advance on '-'/','/non-printable)
    for slot in out[..6].iter_mut() {
        if i < chars.len() {
            let c = chars[i];
            let cu = c as u32;
            if c == '-' || c == ',' || !(0x21..=0x7E).contains(&cu) {
                // non-advancing: stays on the same source char, slot left as space
            } else {
                *slot = (c.to_ascii_uppercase() as u32 & 0xFF) as u8;
                i += 1;
            }
        }
    }
    let mut ssid: u8 = 0;
    if i < chars.len() && chars[i] == '-' {
        let num: String = chars[i + 1..]
            .iter()
            .take_while(|c| c.is_ascii_digit())
            .collect();
        if let Ok(n) = num.parse::<u32>() {
            ssid = (n & 0x0F) as u8;
        }
    }
    out[6] = 0x30 | ssid;
    out
}

fn strcall_calc(c7: &[u8]) -> String {
    let mut out = String::new();
    for &b in c7.iter().take(6) {
        if b < 0x20 {
            out.push('^');
            out.push((b + 0x40) as char);
        } else if b == 0x20 || b == 0x2C {
            // space / comma dropped
        } else {
            out.push(b as char);
        }
    }
    let ssid = c7.get(6).copied().unwrap_or(0) & 0x0F;
    if ssid != 0 {
        out.push('-');
        out.push_str(&ssid.to_string());
    }
    out
}

#[rustler::nif]
fn build_call<'a>(env: Env<'a>, s: String) -> Binary<'a> {
    to_binary(env, &build_call_calc(&s))
}

#[rustler::nif]
fn strcall(c7: Binary) -> String {
    strcall_calc(c7.as_slice())
}

// =============================================================================
// 3. KISS framing + optional link CRC (two interoperable variants)
//    Both are host<->TNC link-integrity CRCs over cmd+payload; neither is the
//    AX.25 on-air FCS. Selected per frame by the command byte on RX.
//
//    RMNC (Jost DK7WJ; same lineage as FlexNet): non-reflected 256-entry table
//      (poly 0x8408, per-entry init 0xFFFF); update crc = table[(crc>>8)^b] ^
//      (crc<<8), init 0xFFFF; appended hi-then-lo; command byte 0x20; RX accept
//      residual 0x7070. Bit-identical to TheNetNode's rmnc_crc.
//
//    SMACK (Schiefer DL5UE / Deyke DK5SG, 1991): CRC-16/ARC (reflected poly
//      0xA001, init 0x0000); appended lo-then-hi; command byte MSB 0x80; RX
//      residual 0x0000.
// =============================================================================
fn kiss_build_table() -> [u16; 256] {
    let mut t = [0u16; 256];
    for (i, slot) in t.iter_mut().enumerate() {
        let mut di: u16 = 0xFFFF;
        let mut ax = i as u16;
        for _ in 0..8 {
            if (ax ^ di) & 1 != 0 {
                di = (di >> 1) ^ 0x8408;
            } else {
                di >>= 1;
            }
            ax >>= 1;
        }
        *slot = di;
    }
    t
}

fn kiss_table() -> &'static [u16; 256] {
    static TABLE: OnceLock<[u16; 256]> = OnceLock::new();
    TABLE.get_or_init(kiss_build_table)
}

// RMNC KISS CRC (see the table note above).
fn kiss_crc_calc(data: &[u8]) -> u16 {
    let t = kiss_table();
    let mut crc: u16 = 0xFFFF;
    for &b in data {
        let idx = (((crc >> 8) ^ (b as u16)) & 0xFF) as usize;
        crc = t[idx] ^ (crc << 8);
    }
    crc
}

// SMACK KISS CRC = CRC-16/ARC (reflected poly 0xA001, init 0x0000, residual 0).
fn smack_crc_calc(data: &[u8]) -> u16 {
    let mut crc: u16 = 0x0000;
    for &b in data {
        crc ^= b as u16;
        for _ in 0..8 {
            if crc & 1 != 0 {
                crc = (crc >> 1) ^ 0xA001;
            } else {
                crc >>= 1;
            }
        }
    }
    crc
}

const FEND: u8 = 0xC0;
const FESC: u8 = 0xDB;
const TFEND: u8 = 0xDC;
const TFESC: u8 = 0xDD;

fn kiss_escape(out: &mut Vec<u8>, b: u8) {
    match b {
        FEND => {
            out.push(FESC);
            out.push(TFEND);
        }
        FESC => {
            out.push(FESC);
            out.push(TFESC);
        }
        _ => out.push(b),
    }
}

// crc_mode: 0 = none, 1 = RMNC (hi-then-lo), 2 = SMACK (lo-then-hi).
fn kiss_frame_calc(cmd: u8, payload: &[u8], crc_mode: u8) -> Vec<u8> {
    let mut body = Vec::with_capacity(1 + payload.len());
    body.push(cmd);
    body.extend_from_slice(payload);

    let mut out = vec![FEND];
    for &b in &body {
        kiss_escape(&mut out, b);
    }
    match crc_mode {
        1 => {
            let crc = kiss_crc_calc(&body);
            kiss_escape(&mut out, (crc >> 8) as u8); // RMNC: high byte first
            kiss_escape(&mut out, (crc & 0xFF) as u8);
        }
        2 => {
            let crc = smack_crc_calc(&body);
            kiss_escape(&mut out, (crc & 0xFF) as u8); // SMACK: low byte first
            kiss_escape(&mut out, (crc >> 8) as u8);
        }
        _ => {}
    }
    out.push(FEND);
    out
}

#[rustler::nif]
fn kiss_crc(data: Binary) -> u16 {
    kiss_crc_calc(data.as_slice())
}

#[rustler::nif]
fn smack_crc(data: Binary) -> u16 {
    smack_crc_calc(data.as_slice())
}

#[rustler::nif]
fn kiss_frame<'a>(env: Env<'a>, cmd: u8, payload: Binary, crc_mode: u8) -> Binary<'a> {
    to_binary(env, &kiss_frame_calc(cmd, payload.as_slice(), crc_mode))
}

// =============================================================================
// 4. 6PACK serial TNC codec (public 6PACK protocol; spec by Welwarsky DG2FEF)
//    A channel-data packet `TXD · DATA… · CS` is carried between two SOF control
//    bytes. On the wire the packet bytes are packed 6 bits per serial byte (top
//    two bits reserved for control classes): three 8-bit bytes spread across four
//    6-bit groups. The additive checksum makes `channel + Σ(payload) + CS ≡ 0xFF`.
//      SOF   = 0100 0ccc  (0x40 | channel, channel 0..7)
//      data  = 00xxxxxx   (6 payload bits)
//      EOF   = 0x40       (closing SOF)
// =============================================================================

/// Pack 8-bit bytes into 6-bit groups (3 bytes -> 4 groups), streaming so a
/// trailing partial group emits the minimum number of 6-bit bytes.
fn sixpack_pack(payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(payload.len() * 4 / 3 + 2);
    let mut carry: u8 = 0;
    for (i, &b) in payload.iter().enumerate() {
        match i % 3 {
            0 => {
                out.push(b & 0x3F);
                carry = (b >> 2) & 0x30;
            }
            1 => {
                out.push(carry | (b & 0x0F));
                carry = (b >> 2) & 0x3C;
            }
            _ => {
                out.push(carry | (b & 0x03));
                out.push((b >> 2) & 0x3F);
                carry = 0;
            }
        }
    }
    if !payload.is_empty() && !payload.len().is_multiple_of(3) {
        out.push(carry); // flush the pending partial group
    }
    out
}

/// Inverse of `sixpack_pack`: 6-bit groups (4) -> 8-bit bytes (3), streaming.
fn sixpack_unpack(packed: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(packed.len() * 3 / 4 + 1);
    let mut hold: u8 = 0;
    for (i, &g) in packed.iter().enumerate() {
        match i % 4 {
            0 => hold = g & 0x3F,
            1 => {
                out.push(hold | ((g & 0x30) << 2));
                hold = g & 0x0F;
            }
            2 => {
                out.push(hold | ((g & 0x3C) << 2));
                hold = g & 0x03;
            }
            _ => out.push(hold | (g << 2)),
        }
    }
    out
}

fn sixpack_encode_calc(channel: u8, payload: &[u8]) -> Vec<u8> {
    let sum: u32 = channel as u32 + payload.iter().map(|&b| b as u32).sum::<u32>();
    let cs = !(sum as u8); // channel + Σpayload + cs ≡ 0xFF (one's complement)
    let mut inner: Vec<u8> = payload.to_vec();
    inner.push(cs);

    let mut wire = Vec::with_capacity(inner.len() * 4 / 3 + 3);
    wire.push(0x40 | (channel & 0x07)); // SOF
    wire.extend_from_slice(&sixpack_pack(&inner));
    wire.push(0x40); // EOF
    wire
}

// (channel, payload) on success; an error atom otherwise.
mod sixpack_err {
    rustler::atoms! { bad_frame, bad_sof, bad_checksum }
}

fn sixpack_decode_calc(wire: &[u8]) -> Result<(u8, Vec<u8>), rustler::types::atom::Atom> {
    if wire.len() < 2 {
        return Err(sixpack_err::bad_frame());
    }
    let sof = wire[0];
    if sof & 0xF8 != 0x40 {
        return Err(sixpack_err::bad_sof()); // not 0100 0ccc
    }
    let channel = sof & 0x07;
    if wire[wire.len() - 1] & 0xF8 != 0x40 {
        return Err(sixpack_err::bad_frame()); // missing closing SOF
    }
    let unpacked = sixpack_unpack(&wire[1..wire.len() - 1]);
    if unpacked.is_empty() {
        return Err(sixpack_err::bad_frame());
    }
    let sum: u32 = channel as u32 + unpacked.iter().map(|&b| b as u32).sum::<u32>();
    if sum & 0xFF != 0xFF {
        return Err(sixpack_err::bad_checksum());
    }
    let payload = unpacked[..unpacked.len() - 1].to_vec(); // drop CS
    Ok((channel, payload))
}

#[rustler::nif]
fn sixpack_encode<'a>(env: Env<'a>, channel: u8, payload: Binary) -> Binary<'a> {
    to_binary(env, &sixpack_encode_calc(channel, payload.as_slice()))
}

#[rustler::nif]
fn sixpack_decode<'a>(env: Env<'a>, wire: Binary) -> Term<'a> {
    match sixpack_decode_calc(wire.as_slice()) {
        Ok((channel, payload)) => {
            let bin = to_binary(env, &payload);
            (rustler::types::atom::ok(), (channel, bin)).encode(env)
        }
        Err(reason) => (rustler::types::atom::error(), reason).encode(env),
    }
}

rustler::init!("Elixir.FluxNative");
