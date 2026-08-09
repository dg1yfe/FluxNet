//! FluxNet native primitives.
//!
//! Pure, hot, non-blocking functions exposed to the BEAM as NIFs (ADR-0011 /
//! FD-4). Held bit-exact to the golden vectors in `test/vectors/`.

use rustler::Binary;

/// CRC-16/X-25 — the AX.25 frame-check sequence.
///
/// Reflected algorithm: poly `0x8408`, init `0xFFFF`, xorout `0xFFFF`
/// (residual `0xF0B8`). `crc16_x25(b"123456789") == 0x906E`.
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

rustler::init!("Elixir.FluxNative");
