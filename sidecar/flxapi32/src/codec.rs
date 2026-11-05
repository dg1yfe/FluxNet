//! Pure, host-testable pieces of the client DLL: the local helpers the original
//! `Flxapi32.dll` (2000 build) computes without the kernel, and the request
//! encoders whose byte layout matters. Each function cites the original's code
//! (`work/unpacked/Flxapi32.dll`, image base `0x10000000`, capstone disassembly).

/// FRAME descriptor size and the fields the client touches.
pub const FRAME_LEN: usize = 0x60;
pub mod desc {
    pub const PEER: usize = 0x00; // 7-byte internal call (peer)
    pub const OWN: usize = 0x07; // 7-byte internal call (own)
    pub const DIGI_COUNT: usize = 0x0E;
    pub const PORT: usize = 0x10;
    pub const UI_FLAG: usize = 0x11; // 1 for UI
    pub const PID: usize = 0x12;
    pub const UI_TYPE: usize = 0x13; // 0x0A for UI
    pub const UI_X14: usize = 0x14; // =1 (l2_send_ui)
    pub const UI_ARG_FLAG: usize = 0x15; // l2_send_ui "flag" argument
    pub const UI_X19: usize = 0x19; // =1 (l2_send_ui)
    pub const LEN: usize = 0x1E; // u16 payload length
    pub const PTR: usize = 0x20; // u32 client-local payload pointer
    pub const DIGIS: usize = 0x28; // 7 bytes each
}

/// `build_call(out7, ascii)` @ `0x10003ea0`: up to 6 chars, each `0x20 < c < 0x7F`
/// and not `-`/`,`, upper-cased; from the first other char on, pad with spaces
/// (the source pointer stops there). Byte 6 = `'0'`, or `'0' | (atoi & 0x0F)` when
/// that char is `-` followed by a digit. Returns the SSID byte in that case, else 0.
pub fn build_call(ascii: &[u8]) -> ([u8; 7], u8) {
    let mut out = [b' '; 7];
    let mut src = 0usize;
    let at = |i: usize| ascii.get(i).copied().unwrap_or(0);
    for slot in out.iter_mut().take(6) {
        let c = at(src);
        if c > 0x20 && c < 0x7F && c != b'-' && c != b',' {
            *slot = c.to_ascii_uppercase();
            src += 1;
        } else {
            *slot = b' ';
        }
    }
    out[6] = 0x30;
    if at(src) == b'-' && at(src + 1).is_ascii_digit() {
        let digits: String = ascii[src + 1..]
            .iter()
            .take_while(|c| c.is_ascii_digit())
            .map(|&c| c as char)
            .collect();
        let n: u32 = digits.parse().unwrap_or(0);
        out[6] = 0x30 + (n & 0x0F) as u8;
        return (out, out[6]);
    }
    (out, 0)
}

/// `strcall(out, in7)` @ `0x10003e40`: render a 7-byte internal call. For each of
/// the 6 chars: `< 0x20` → `'^'` + (c + 0x40); space and `,` are skipped; others
/// copied (no case change). Then `-N` if `in7[6] & 0x0F` is nonzero.
pub fn strcall(in7: &[u8]) -> Vec<u8> {
    let mut s = Vec::with_capacity(10);
    for &c in in7.iter().take(6) {
        if c < 0x20 {
            s.push(b'^');
            s.push(c.wrapping_add(0x40));
        } else if c != b' ' && c != b',' {
            s.push(c);
        }
    }
    let ssid = in7.get(6).copied().unwrap_or(0) & 0x0F;
    if ssid != 0 {
        s.push(b'-');
        s.extend_from_slice(ssid.to_string().as_bytes());
    }
    s
}

/// `strpath(out, FRAME*)` @ `0x10003f50`: the port number (decimal) when node mode
/// is off and `desc[0x10] != 0`, then each digipeater rendered with [`strcall`],
/// separated by a single space. (The peer is **not** part of it.) `node` is the
/// `check_node()` result the original queries at `0x10003f69`.
pub fn strpath(d: &[u8], node: bool) -> Vec<u8> {
    let mut s = Vec::new();
    if d.len() < FRAME_LEN {
        return s;
    }
    if !node && d[desc::PORT] != 0 {
        s.extend_from_slice(d[desc::PORT].to_string().as_bytes());
    }
    let n = d[desc::DIGI_COUNT] as usize;
    if n == 0 || n > 8 {
        return s;
    }
    for i in 0..n {
        if !s.is_empty() {
            s.push(b' ');
        }
        let off = desc::DIGIS + 7 * i;
        if off + 7 <= d.len() {
            s.extend_from_slice(&strcall(&d[off..off + 7]));
        }
    }
    s
}

/// Two strings in one buffer, as `build_frame` (`0x10002ff0`) and `l2_check_path`
/// (`0x10002a70`) send them: `wsprintfA(buf, "%s %s", a, b)` with the separating
/// space then overwritten by NUL → `a \0 b \0`, zero-padded to `size`.
pub fn two_strings(a: &[u8], b: &[u8], size: usize) -> Vec<u8> {
    let mut v = Vec::with_capacity(size);
    v.extend_from_slice(a);
    v.push(0);
    v.extend_from_slice(b);
    v.push(0);
    v.resize(size.max(v.len()), 0);
    v.truncate(size);
    v
}

/// The UI fields `l2_send_ui` (`0x10002b60`) sets on the `build_frame` descriptor
/// before `l2_send_f`: +0x11=1, +0x12=pid, +0x13=0x0A, +0x14=1, +0x15=flag, +0x19=1,
/// +0x1e=len, +0x20=payload pointer.
pub fn set_ui_fields(d: &mut [u8], pid: u8, flag: u8, len: u16, ptr: u32) {
    d[desc::UI_FLAG] = 1;
    d[desc::PID] = pid;
    d[desc::UI_TYPE] = 0x0A;
    d[desc::UI_X14] = 1;
    d[desc::UI_ARG_FLAG] = flag;
    d[desc::UI_X19] = 1;
    d[desc::LEN..desc::LEN + 2].copy_from_slice(&len.to_le_bytes());
    d[desc::PTR..desc::PTR + 4].copy_from_slice(&ptr.to_le_bytes());
}

/// `l2_tx_frame` (`0x100030b0`) request: the 96-byte descriptor, then the payload
/// at +0x60 (`len` from +0x1e; a length > 600 is sent as 0, as the original does).
pub fn tx_frame_request(d: &[u8], payload: &[u8]) -> Vec<u8> {
    let mut v = d[..FRAME_LEN].to_vec();
    let mut len = u16::from_le_bytes([d[desc::LEN], d[desc::LEN + 1]]) as usize;
    if len > 600 {
        len = 0;
        v[desc::LEN] = 0;
        v[desc::LEN + 1] = 0;
    }
    v.extend_from_slice(&payload[..len.min(payload.len())]);
    v
}

/// CRC-16/X.25 table step (poly 0x1021 reflected = 0x8408), as `calc_crc_ccitt`
/// (`0x10001050`) / `check_crc_ccitt` (`0x10001000`).
fn crc_update(mut crc: u16, data: &[u8]) -> u16 {
    for &b in data {
        crc ^= b as u16;
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0x8408
            } else {
                crc >> 1
            };
        }
    }
    crc
}

/// `calc_crc_ccitt(buf, len)`: init 0xFFFF, final xor 0xFFFF.
pub fn calc_crc(data: &[u8]) -> u16 {
    crc_update(0xFFFF, data) ^ 0xFFFF
}

/// `check_crc_ccitt(buf, len)`: over data+FCS, no final xor, good residue 0xF0B8.
pub fn check_crc(data: &[u8]) -> bool {
    crc_update(0xFFFF, data) == 0xF0B8
}

/// `dtexp(short)` @ `0x100020f0` (an expiry gate): `arg == 2 ? 0x4AC4A0 : -1`.
pub fn dtexp(arg: i16) -> i32 {
    if arg.wrapping_sub(2) == 0 {
        0x004A_C4A0
    } else {
        -1
    }
}

/// `to_flat(segoff)` @ `0x10002750` on NT (no VxD base): `seg * 16 + off`.
pub fn to_flat(segoff: u32) -> u32 {
    ((segoff >> 16) << 4).wrapping_add(segoff & 0xFFFF)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_call_matches_original_rules() {
        assert_eq!(build_call(b"n0pax"), (*b"N0PAX \x30", 0));
        assert_eq!(build_call(b"N0PAX-3"), (*b"N0PAX \x33", 0x33));
        assert_eq!(build_call(b"DB0ABCD"), (*b"DB0ABC\x30", 0), "6 chars max");
        assert_eq!(build_call(b"AB,CD"), (*b"AB    \x30", 0), "stops at ','");
        assert_eq!(build_call(b"X-15"), (*b"X     \x3f", 0x3f));
        assert_eq!(build_call(b"X-17"), (*b"X     \x31", 0x31), "& 0x0F");
        assert_eq!(build_call(b"X-A"), (*b"X     \x30", 0), "'-' needs a digit");
    }

    #[test]
    fn strcall_renders_internal_form() {
        assert_eq!(strcall(b"N0PAX \x30"), b"N0PAX");
        assert_eq!(strcall(b"N0PAX \x33"), b"N0PAX-3");
        assert_eq!(strcall(b"DB0ABC\x3f"), b"DB0ABC-15");
        assert_eq!(strcall(b"A\x01    \x30"), b"A^A", "control char");
        assert_eq!(strcall(b"n0pax \x30"), b"n0pax", "no case change");
    }

    #[test]
    fn strpath_port_and_digis() {
        let mut d = [0u8; FRAME_LEN];
        assert_eq!(strpath(&d, false), b"");
        d[desc::PORT] = 3;
        assert_eq!(strpath(&d, false), b"3");
        assert_eq!(strpath(&d, true), b"", "no port in node mode");
        d[desc::DIGI_COUNT] = 2;
        d[desc::DIGIS..desc::DIGIS + 7].copy_from_slice(b"DB0AA \x30");
        d[desc::DIGIS + 7..desc::DIGIS + 14].copy_from_slice(b"DB0BB \x31");
        assert_eq!(strpath(&d, false), b"3 DB0AA DB0BB-1");
        d[desc::PORT] = 0;
        assert_eq!(strpath(&d, false), b"DB0AA DB0BB-1");
        d[desc::DIGI_COUNT] = 9;
        assert_eq!(strpath(&d, false), b"", "more than 8 digis: nothing");
    }

    #[test]
    fn two_strings_layout() {
        let v = two_strings(b"N0PAX-3", b"N0NOD", 0x100);
        assert_eq!(v.len(), 0x100);
        assert_eq!(&v[..14], b"N0PAX-3\0N0NOD\0");
        assert!(v[14..].iter().all(|&b| b == 0));
    }

    #[test]
    fn ui_fields_and_tx_request() {
        let mut d = [0u8; FRAME_LEN];
        set_ui_fields(&mut d, 0xF0, 0, 3, 0x1234_5678);
        assert_eq!(
            (d[0x11], d[0x12], d[0x13], d[0x14], d[0x15], d[0x19]),
            (1, 0xF0, 0x0A, 1, 0, 1)
        );
        assert_eq!(&d[0x1e..0x20], &3u16.to_le_bytes());
        let r = tx_frame_request(&d, b"abcdef");
        assert_eq!(r.len(), FRAME_LEN + 3);
        assert_eq!(&r[FRAME_LEN..], b"abc", "payload at +0x60, len from +0x1e");
        d[0x1e..0x20].copy_from_slice(&700u16.to_le_bytes());
        let r = tx_frame_request(&d, &[0u8; 700]);
        assert_eq!(r.len(), FRAME_LEN, ">600 is sent as 0");
        assert_eq!(&r[0x1e..0x20], &[0, 0]);
    }

    #[test]
    fn crc_x25() {
        // CRC-16/X.25 check value for "123456789" is 0x906E.
        assert_eq!(calc_crc(b"123456789"), 0x906E);
        let mut f = b"123456789".to_vec();
        let c = calc_crc(&f);
        f.extend_from_slice(&c.to_le_bytes()); // append_crc_ccitt: LE
        assert!(check_crc(&f));
        f[0] ^= 1;
        assert!(!check_crc(&f));
    }

    #[test]
    fn small_helpers() {
        assert_eq!(dtexp(2), 0x4AC4A0);
        assert_eq!(dtexp(3), -1);
        assert_eq!(to_flat(0x1234_0010), 0x12340 + 0x10);
    }
}
