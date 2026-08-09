//! FluxNet native primitives.
//!
//! Pure, hot, non-blocking functions exposed to the BEAM as NIFs (ADR-0011 /
//! FD-4). Held bit-exact to the golden vectors in `test/vectors/`. Each function
//! is a direct port of the verified executable spec (the FlexNet oracle's
//! `reference.py`), which was validated against the original binaries.

use rustler::{Binary, Env, OwnedBinary};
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
        let num: String = chars[i + 1..].iter().take_while(|c| c.is_ascii_digit()).collect();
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
// 3. KISS framing + FlexNet (SMACK) checksum
//    Non-standard CRC: 256-entry table (poly 0x8408, per-entry init 0xFFFF);
//    update crc = table[(crc>>8) ^ b] ^ (crc<<8), init 0xFFFF. Covers cmd+payload.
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

fn kiss_crc_calc(data: &[u8]) -> u16 {
    let t = kiss_table();
    let mut crc: u16 = 0xFFFF;
    for &b in data {
        let idx = (((crc >> 8) ^ (b as u16)) & 0xFF) as usize;
        crc = t[idx] ^ (crc << 8);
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

fn kiss_frame_calc(cmd: u8, payload: &[u8], checksum: bool) -> Vec<u8> {
    let mut body = Vec::with_capacity(1 + payload.len());
    body.push(cmd);
    body.extend_from_slice(payload);

    let mut out = vec![FEND];
    for &b in &body {
        kiss_escape(&mut out, b);
    }
    if checksum {
        let crc = kiss_crc_calc(&body);
        kiss_escape(&mut out, (crc >> 8) as u8); // high byte first
        kiss_escape(&mut out, (crc & 0xFF) as u8);
    }
    out.push(FEND);
    out
}

#[rustler::nif]
fn kiss_crc(data: Binary) -> u16 {
    kiss_crc_calc(data.as_slice())
}

#[rustler::nif]
fn kiss_frame<'a>(env: Env<'a>, cmd: u8, payload: Binary, checksum: bool) -> Binary<'a> {
    to_binary(env, &kiss_frame_calc(cmd, payload.as_slice(), checksum))
}

rustler::init!("Elixir.FluxNative");
