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

/// Encode `"CALL"` or `"CALL-SSID"` into the 7-byte internal form, following
/// FLEXCTL's `FUN_401860` (analysis repo, `api-flxapi32-structs.md`, "Connect
/// path" §2 token rules; derived from disassembly):
/// * copy up to 6 bytes while each is `0x20 < c < 0x7F` and not `-` or `,`,
///   upper-cased; pad with `0x20` from the first other byte on;
/// * byte 6 = `0x30`, or `0x30 | (atoi(p+1) & 0x0F)` if the byte after the copied
///   part is `-` followed by a digit.
pub fn encode(call: &str) -> [u8; CALL_LEN] {
    encode_bytes(call.as_bytes())
}

/// [`encode`] on raw bytes (a token from a request buffer).
pub fn encode_bytes(tok: &[u8]) -> [u8; CALL_LEN] {
    let mut out = [b' '; CALL_LEN];
    out[6] = 0x30;
    let mut i = 0;
    while i < 6 && i < tok.len() {
        let c = tok[i];
        if !(c > 0x20 && c < 0x7F) || c == b'-' || c == b',' {
            break;
        }
        out[i] = c.to_ascii_uppercase();
        i += 1;
    }
    if tok.get(i) == Some(&b'-') && tok.get(i + 1).is_some_and(|c| c.is_ascii_digit()) {
        out[6] = 0x30 | (atoi(&tok[i + 1..]) & 0x0F) as u8;
    }
    out
}

/// C `atoi` on the leading decimal digits (no sign handling needed here).
fn atoi(b: &[u8]) -> u32 {
    b.iter()
        .take_while(|c| c.is_ascii_digit())
        .fold(0u32, |n, c| {
            n.wrapping_mul(10).wrapping_add((c - b'0') as u32)
        })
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
    fn encode_follows_flexctl_token_rules() {
        assert_eq!(&encode("N0PAX-3"), b"N0PAX \x33");
        assert_eq!(&encode(""), b"      \x30", "empty -> spaces, SSID 0");
        assert_eq!(&encode("ABCDEFG-1"), b"ABCDEF\x30", "7th char is not '-'");
        assert_eq!(&encode("DB0ABC-15"), b"DB0ABC\x3f");
        assert_eq!(
            &encode("DB0ABC-x"),
            b"DB0ABC\x30",
            "'-' not followed by a digit"
        );
        assert_eq!(&encode("AB,CD"), b"AB    \x30", "',' ends the call");
    }

    #[test]
    fn round_trips() {
        for c in ["DB0PR", "DB0PR-5", "DL1ABC-15", "N0CALL"] {
            assert_eq!(decode(&encode(c)), c);
        }
    }
}
