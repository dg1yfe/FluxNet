//! FlexNet's **internal 7-byte callsign form** (the form used in FRAME
//! descriptors and `.FPR` files) — reverse-engineered from `build_call` /
//! `strcall` and documented in the analysis project's `data-formats.md`:
//!
//! * bytes `[0..5]`: 6 characters, **uppercase ASCII, space-padded** (`0x20`);
//!   the encoder stops at `-`, `,`, or any non-printable.
//! * byte `[6]`: SSID as `0x30 | (SSID & 0x0F)` (an ASCII digit/char); decode is
//!   `byte[6] & 0x0F`.
//!
//! This is **not** the on-air AX.25 address encoding (no `<<1`, no SSID-in-bits).

pub const CALL_LEN: usize = 7;

/// Encode `"CALL"` or `"CALL-SSID"` into the 7-byte internal form.
pub fn encode(call: &str) -> [u8; CALL_LEN] {
    let (base, ssid) = split_ssid(call);
    let mut out = [b' '; CALL_LEN];
    for (i, ch) in base.chars().take(6).enumerate() {
        if ch == ',' || (ch as u32) < 0x20 {
            break;
        }
        out[i] = (ch as u8).to_ascii_uppercase();
    }
    out[6] = 0x30 | (ssid & 0x0F);
    out
}

/// Decode the 7-byte internal form back to `"CALL"` / `"CALL-SSID"`.
pub fn decode(b: &[u8]) -> String {
    let base: String = b.iter().take(6).map(|&c| c as char).collect();
    let base = base.trim_end().to_string();
    match b.get(6).copied().unwrap_or(0x30) & 0x0F {
        0 => base,
        ssid => format!("{base}-{ssid}"),
    }
}

fn split_ssid(call: &str) -> (&str, u8) {
    match call.split_once('-') {
        Some((base, ssid)) => (base, ssid.trim().parse().unwrap_or(0)),
        None => (call, 0),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_basic_and_ssid() {
        assert_eq!(&encode("DB0ABC"), b"DB0ABC\x30");
        assert_eq!(&encode("DB0ABC-1"), b"DB0ABC\x31");
        assert_eq!(&encode("DL1X"), b"DL1X  \x30", "space-padded to 6");
        assert_eq!(encode("db0abc")[0], b'D', "uppercased");
    }

    #[test]
    fn decode_basic_and_ssid() {
        assert_eq!(decode(b"DB0ABC\x30"), "DB0ABC");
        assert_eq!(decode(b"DB0ABC\x31"), "DB0ABC-1");
        assert_eq!(decode(b"DL1X  \x30"), "DL1X");
    }

    #[test]
    fn round_trips() {
        for c in ["DB0PR", "DB0PR-5", "DL1ABC-15", "N0CALL"] {
            assert_eq!(decode(&encode(c)), c);
        }
    }
}
