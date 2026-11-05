//! The `axr_*` AX.25 route table, client side: pure logic on the shared route
//! region, host-testable.
//!
//! The original `Flxapi32.dll` (2000 build, image base `0x10000000`) works on the
//! region directly, under the route mutex, without the mailbox. This module is a
//! **control-flow-faithful translation** of its helpers, from the disassembly of
//! `work/unpacked/Flxapi32.dll` in the analysis repo (addresses cited per function).
//! Layout: analysis repo `router-axr.md` §3:
//! - region header: `+4` change counter, `+8` record count;
//! - records from `+0x0C`, 49 bytes each, sorted by destination;
//! - record: `[0..7]` destination, `[7..14]` neighbour, or a port when `[7] < 0x10`;
//!   `[0x0e]` volatile change counter, `[0x0f]` hop metric, `[0x24]` u32 time,
//!   `[0x2c]` UI handle, `[0x30]` type (2 learned, 3 manual, 4 permanent).
//!
//! Where the binary differs from the doc's summary, the binary wins. Each case is
//! marked **(binary)**:
//! - `store_entry(dest, nb, type, hop)`: argument 3 is the **type**, argument 4
//!   the **hop**. The original's own call sites prove it: `l2_get_ui` calls
//!   `axr_store_route(rec, 1, 2, 0)`, with 2 = learned. The doc names them the
//!   other way round.
//! - The "SSID-fallback" search mode (`0x10001f90`, mode 1 of `0x10002010`) only
//!   ever finds an **exact** match. With equal names it returns "found" only when
//!   both SSID bytes are equal, exactly like mode 0.
//! - `insert` and `kill` truncate their `memmove` length to **16 bits**
//!   (`add ax, 0xc; movzx`), so a move of more than 65535 bytes (about 1337
//!   records after the position) is cut short. This is reproduced.
//!
//! Deliberately **not** reproduced, because FluxNet's server owns the table and its
//! persistence: loading `AXR.FPR` when the region is first created (`DllMain`
//! `0x100011ed`), and `axr_chk`'s save to `AXR.FPR` every 300 calls.

/// Region size: 12-byte header + 50 000 × 49-byte records (`0x25625C`).
#[cfg_attr(not(windows), allow(dead_code))]
pub const REGION_SIZE: usize = 0x0025_625C;
pub const HEADER_LEN: usize = 0x0C;
pub const REC_LEN: usize = 49;
pub const MAX_RECORDS: u32 = 50_000; // insert refuses at count >= 0xC350
pub const OFF_CHANGE: usize = 4;
pub const OFF_COUNT: usize = 8;
/// Record fields.
pub const R_NB: usize = 7;
pub const R_CHANGED: usize = 0x0e;
pub const R_HOP: usize = 0x0f;
pub const R_TIME: usize = 0x24;
pub const R_THND: usize = 0x2c;
pub const R_TYPE: usize = 0x30;
/// Route types.
pub const LEARNED: u8 = 2;
pub const MANUAL: u8 = 3;
pub const PERMANENT: u8 = 4;
/// `axr_ver` (`0x100019f0`).
pub const VERSION: u32 = 4;

/// FRAME descriptor fields used here (analysis repo `api-flxapi32-structs.md`).
mod f {
    pub const PEER: usize = 0x00;
    pub const OWN: usize = 0x07;
    pub const NDIGI: usize = 0x0e;
    pub const REPEATED: usize = 0x0f;
    pub const PORT: usize = 0x10;
    pub const MODE: usize = 0x11;
    pub const DIGIS: usize = 0x28;
}

fn rd32(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes(b[o..o + 4].try_into().unwrap())
}
fn wr32(b: &mut [u8], o: usize, v: u32) {
    b[o..o + 4].copy_from_slice(&v.to_le_bytes());
}

/// The record count (`axr_cnt`, `0x10001620`).
pub fn count(region: &[u8]) -> u32 {
    rd32(region, OFF_COUNT)
}
/// The change counter (`axr_chk` polls it).
pub fn change(region: &[u8]) -> u32 {
    rd32(region, OFF_CHANGE)
}
fn bump_change(region: &mut [u8]) {
    let v = change(region).wrapping_add(1);
    wr32(region, OFF_CHANGE, v);
}

/// Offset of record `i`, or `None` if `i >= count` (`0x10001fe0`; the comparison
/// is signed).
pub fn rec_at(region: &[u8], i: i32) -> Option<usize> {
    if (count(region) as i32) > i {
        Some(HEADER_LEN + (i as usize) * REC_LEN)
    } else {
        None
    }
}

/// Binary search by destination (`0x10002010`). Returns `(result, pos)`: `result`
/// is 0 for found, else the last comparison (negative: the key sorts before
/// `pos`'s record, positive: after it; -1 for an empty table). `pos` is the last probed record (the
/// record start for an empty table). `mode` is the search mode; see the module docs.
pub fn bsearch(region: &[u8], key: &[u8], mode: u32) -> (i32, usize) {
    let mut pos = HEADER_LEN;
    let mut edx: i32 = -1;
    let mut lo: i32 = 0;
    let mut hi: i32 = count(region) as i32 - 1;
    if hi < 0 {
        return (edx, pos);
    }
    loop {
        let mid = (lo + hi) / 2; // cdq; sub; sar: rounds toward zero
        pos = HEADER_LEN + (mid as usize) * REC_LEN;
        let rec = &region[pos..pos + 7];
        edx = match key[..6].cmp(&rec[..6]) {
            std::cmp::Ordering::Equal => 0,
            std::cmp::Ordering::Less => -1,
            std::cmp::Ordering::Greater => 1,
        };
        if edx == 0 {
            let ksid = key[6];
            let rsid = rec[6];
            edx = ksid as i32 - rsid as i32;
            if mode == 0 {
                if edx == 0 {
                    return (0, pos);
                }
            } else if edx >= 0 && rsid >= ksid {
                return (0, pos);
            }
        }
        if edx < 0 {
            hi = mid - 1;
        } else {
            lo = mid + 1;
        }
        if hi < lo {
            return (edx, pos);
        }
    }
}

/// Exact lookup (`0x10001f60`).
pub fn find_exact(region: &[u8], key: &[u8]) -> Option<usize> {
    match bsearch(region, key, 0) {
        (0, pos) => Some(pos),
        _ => None,
    }
}

/// The "fuzzy" lookup (`0x10001f90`): mode 0, then mode 1, which in this build
/// finds the same records (see the module docs).
pub fn find_fuzzy(region: &[u8], key: &[u8]) -> Option<usize> {
    if let (0, pos) = bsearch(region, key, 0) {
        return Some(pos);
    }
    match bsearch(region, key, 1) {
        (0, pos) => Some(pos),
        _ => None,
    }
}

/// `memmove` within the region, with the original's u16 length truncation.
fn shift(region: &mut [u8], dst: usize, src: usize, len32: usize) {
    let len = len32 & 0xffff;
    region.copy_within(src..src + len, dst);
}

/// Insert or overwrite a 49-byte record (`0x10001de0`).
pub fn insert(region: &mut [u8], rec: &[u8; REC_LEN]) {
    let (r, mut pos) = bsearch(region, &rec[..7], 0);
    if r != 0 {
        let n = count(region);
        if n >= MAX_RECORDS {
            return;
        }
        if r > 0 {
            pos += REC_LEN;
        }
        let k = (pos - HEADER_LEN) / REC_LEN;
        let len = (n as usize).wrapping_sub(k).wrapping_mul(REC_LEN);
        shift(region, pos + REC_LEN, pos, len);
        wr32(region, OFF_COUNT, n + 1);
    }
    region[pos..pos + REC_LEN].copy_from_slice(rec);
    region[pos + R_CHANGED] = region[pos + R_CHANGED].wrapping_add(1);
    bump_change(region);
}

/// Add or update the edge `dest` → `nb` (`0x10001a00`, behind `axr_store_entry`).
/// `now` is `time()` (u32 Unix seconds).
pub fn store_entry(region: &mut [u8], dest: &[u8], nb: &[u8], typ: u8, hop: u8, now: u32) {
    if let Some(r) = find_exact(region, dest) {
        let cur = region[r + R_TYPE];
        if cur == PERMANENT && typ == LEARNED {
            return; // learned never overwrites permanent
        }
        if (cur == typ || typ == LEARNED) && region[r + R_NB..r + R_NB + 7] == nb[..7] {
            if hop == 0 {
                return;
            }
            if region[r + R_HOP] as i32 - hop as i32 == -1 {
                return; // same neighbour, same metric
            }
        }
        region[r + R_TYPE] = typ;
        region[r + R_NB..r + R_NB + 7].copy_from_slice(&nb[..7]);
        if hop != 0 {
            region[r + R_HOP] = hop - 1;
        }
        wr32(region, r + R_TIME, now);
        bump_change(region);
        region[r + R_CHANGED] = region[r + R_CHANGED].wrapping_add(1);
    } else {
        let mut rec = [0u8; REC_LEN];
        rec[0..7].copy_from_slice(&dest[..7]);
        rec[R_NB..R_NB + 7].copy_from_slice(&nb[..7]);
        rec[R_TYPE] = typ;
        if hop == 2 {
            rec[R_HOP] = 1; // (binary) only hop 2 sets a metric on a new record
        }
        wr32(&mut rec, R_TIME, now);
        insert(region, &rec);
    }
}

/// Delete `dest` and repair every record that routed via it (`0x10001e80`).
pub fn kill(region: &mut [u8], dest: &[u8]) {
    let (r, pos) = bsearch(region, dest, 0);
    if r != 0 {
        return;
    }
    let mut i = 0;
    while (i as u32) < count(region) {
        let o = HEADER_LEN + i * REC_LEN;
        if region[o + R_NB..o + R_NB + 7] == dest[..7] {
            // Route via the killed record's own neighbour instead.
            region.copy_within(pos + R_NB..pos + R_NB + 7, o + R_NB);
            region[o + R_CHANGED] = region[o + R_CHANGED].wrapping_add(1);
            bump_change(region);
        }
        i += 1;
    }
    let n = count(region).wrapping_sub(1);
    wr32(region, OFF_COUNT, n);
    let k = (pos - HEADER_LEN) / REC_LEN;
    let len = (n as usize).wrapping_sub(k).wrapping_mul(REC_LEN);
    shift(region, pos, pos + REC_LEN, len);
    bump_change(region);
}

/// Learn a path from a FRAME descriptor (`0x10001b40`, behind `axr_store_route`).
/// `dir` 1 = from the own call (`+0x07`) forward through the repeated digis;
/// otherwise (0, or 2, which the original maps to 0) = from the peer (`+0x00`)
/// back from the last digi down to index `+0x0f`. Each listed station is stored as
/// reachable via the next one. The last one is reachable via the frame's port,
/// unless `node` (`check_node()` != 0), in which case it is stored with an all-zero
/// neighbour. The first edge keeps `typ` and `hop`; later edges get hop 0, and
/// permanent is demoted to manual.
pub fn store_route(
    region: &mut [u8],
    frame: &[u8],
    dir: u32,
    typ: u8,
    hop: u8,
    node: bool,
    now: u32,
) {
    let dir = if dir == 2 { 0 } else { dir };
    // The list: entry 0 = the start call, then up to 8 digis (offsets into `frame`).
    let mut list: Vec<usize> = Vec::with_capacity(9);
    if dir == 1 {
        list.push(f::OWN);
        let rep = frame[f::REPEATED] as i32;
        let mut i = 0;
        while i < rep && list.len() < 9 {
            list.push(f::DIGIS + 7 * i as usize);
            i += 1;
        }
    } else {
        list.push(f::PEER);
        // Deviation, for safety: the original starts at digi `n-1` whatever `n` is,
        // so a malformed descriptor with more than 8 digis makes it read past the
        // 96-byte buffer. Clamped to the 8 digis a descriptor can hold.
        let n = (frame[f::NDIGI] as i32).min(8);
        let rep = frame[f::REPEATED] as i32;
        let mut i = n - 1;
        while i >= rep && list.len() < 9 {
            list.push(f::DIGIS + 7 * i as usize);
            i -= 1;
        }
    }
    let mut typ = typ;
    let mut hop = hop;
    let edges = list.len() - 1;
    for k in 1..=edges {
        let dest = frame[list[k - 1]..list[k - 1] + 7].to_vec();
        let nb = frame[list[k]..list[k] + 7].to_vec();
        store_entry(region, &dest, &nb, typ, hop, now);
        if typ == PERMANENT {
            typ = MANUAL;
        }
        hop = 0;
    }
    let mut local = [0u8; 7];
    if !node {
        local[0] = frame[f::PORT];
    }
    let last = frame[list[edges]..list[edges] + 7].to_vec();
    store_entry(region, &last, &local, typ, hop, now);
}

/// Resolve the full path to the destination of record `rec` (`0x10001c60`, behind
/// `axr_build_route`): `out` (96-byte FRAME) gets own = `from`, peer = `rec[0..7]`,
/// and the digis = the neighbour chain toward the port, nearest first. Returns 0
/// if the chain has more than 8 digis, else 1.
pub fn build_route(region: &[u8], out: &mut [u8], from: &[u8], rec: &[u8], node: bool) -> u32 {
    let rec_dest: [u8; 7] = rec[..7].try_into().unwrap();
    out[f::OWN..f::OWN + 7].copy_from_slice(&from[..7]);
    out[f::PEER..f::PEER + 7].copy_from_slice(&rec_dest);
    out[f::REPEATED] = 0;
    out[f::NDIGI] = 0;
    out[f::MODE] = 1;
    out[f::PORT] = 0;
    let mut chain: Vec<usize> = Vec::new(); // offsets of neighbour calls in the region
    let mut cur = find_exact(region, &rec_dest);
    while let Some(r) = cur {
        if region[r + R_NB] < 0x10 {
            out[f::PORT] = 0x10;
            if !node {
                out[f::PORT] = region[r + R_NB];
            }
            break;
        }
        chain.push(r + R_NB);
        if chain.len() >= 9 {
            break;
        }
        cur = find_exact(region, &region[r + R_NB..r + R_NB + 7]);
    }
    if chain.len() > 8 {
        return 0;
    }
    for (j, &o) in chain.iter().rev().enumerate() {
        let d = f::DIGIS + 7 * j;
        out[d..d + 7].copy_from_slice(&region[o..o + 7]);
    }
    out[f::NDIGI] = chain.len() as u8;
    1
}

/// Apply the table to an outgoing FRAME (`0x10001d50`, `frame_update_route`, run
/// by `build_frame`): while fewer than 8 digis, look up the first hop (the peer if
/// there are no digis, else digi 0). Unknown: done (1). A port: set `+0x10` (1).
/// Otherwise prepend that neighbour as a new first digi. Returns 0 on reaching 8.
pub fn frame_update(region: &[u8], frame: &mut [u8]) -> u32 {
    if frame[f::NDIGI] >= 8 {
        return 0;
    }
    loop {
        let key_off = if frame[f::NDIGI] == 0 {
            f::PEER
        } else {
            f::DIGIS
        };
        let key: [u8; 7] = frame[key_off..key_off + 7].try_into().unwrap();
        let Some(r) = find_exact(region, &key) else {
            return 1;
        };
        if region[r + R_NB] < 0x10 {
            frame[f::PORT] = region[r + R_NB];
            return 1;
        }
        let n = frame[f::NDIGI] as usize;
        frame.copy_within(f::DIGIS..f::DIGIS + 7 * n, f::DIGIS + 7);
        frame[f::DIGIS..f::DIGIS + 7].copy_from_slice(&region[r + R_NB..r + R_NB + 7]);
        frame[f::NDIGI] += 1;
        if frame[f::NDIGI] >= 8 {
            return 0;
        }
    }
}

/// `axr_chk`'s per-record reset after a change broadcast (`0x100012d0`).
pub fn clear_changed(region: &mut [u8]) {
    let mut i = 0;
    while let Some(o) = rec_at(region, i) {
        region[o + R_CHANGED] = 0;
        i += 1;
    }
}

/// Set a record's UI handle (`axr_set_thnd`, `0x10001630`).
pub fn set_thnd(region: &mut [u8], call: &[u8], handle: u32) {
    if let Some(r) = find_exact(region, call) {
        wr32(region, r + R_THND, handle);
    }
}

/// `time()` as the original stores it (u32 Unix seconds).
pub fn now() -> u32 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as u32)
        .unwrap_or(0)
}

// --- Windows: the mapped region and the route mutex --------------------------------------

/// Run `f` on the route region while holding the route mutex, like every locked
/// `axr_*` export of the original (`OpenMutexA(MUTEX_ALL_ACCESS, …)` +
/// `WaitForSingleObject(INFINITE)` per call). `None` when there is no server, no
/// region, or no mutex: the original then skips its work too.
#[cfg(windows)]
pub fn with_locked<R>(f: impl FnOnce(&mut [u8]) -> R) -> Option<R> {
    win::with_locked(|| {}, f)
}
#[cfg(not(windows))]
pub fn with_locked<R>(_f: impl FnOnce(&mut [u8]) -> R) -> Option<R> {
    None
}

/// As [`with_locked`], but run `before` once the route mutex has been **opened**
/// and before waiting on it. `axr_chk` (`0x100012b0`) broadcasts its window message
/// there. Broadcasting while holding the mutex deadlocks: a window that handles the
/// message, such as FLEXCTL's, takes the mutex itself. Measured on 2026-11-05, when
/// an earlier shim build did exactly that.
#[cfg(windows)]
pub fn with_locked_after<R>(before: impl FnOnce(), f: impl FnOnce(&mut [u8]) -> R) -> Option<R> {
    win::with_locked(before, f)
}
#[cfg(not(windows))]
pub fn with_locked_after<R>(_before: impl FnOnce(), _f: impl FnOnce(&mut [u8]) -> R) -> Option<R> {
    None
}

/// Run `f` on the region **without** the mutex (`axr_cnt` and `axr_chk`'s change
/// test read the header unlocked in the original).
#[cfg(windows)]
pub fn with_unlocked<R>(f: impl FnOnce(&mut [u8]) -> R) -> Option<R> {
    win::region().map(f)
}
#[cfg(not(windows))]
pub fn with_unlocked<R>(_f: impl FnOnce(&mut [u8]) -> R) -> Option<R> {
    None
}

/// Broadcast the registered window message `FlexNet Route Change` (`axr_chk`).
///
/// Deviation, for robustness: the original uses `SendMessageA(HWND_BROADCAST, …)`,
/// which blocks for as long as **any** top-level window on the desktop does not
/// process messages. Measured 2026-11-05: the original DLL's `axr_chk` and FLEXCTL
/// hung behind a non-pumping `.NET-BroadcastEventWindow` (the qemu lab's UI driver).
/// Here each window gets at most 500 ms, and windows the system considers hung are
/// skipped (`SMTO_ABORTIFHUNG`). Responsive windows see the same message.
#[cfg(windows)]
pub fn broadcast_route_change(msg: u32) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        SendMessageTimeoutA, HWND_BROADCAST, SMTO_ABORTIFHUNG,
    };
    let mut res = 0usize;
    unsafe { SendMessageTimeoutA(HWND_BROADCAST, msg, 0, 0, SMTO_ABORTIFHUNG, 500, &mut res) };
}
#[cfg(not(windows))]
pub fn broadcast_route_change(_msg: u32) {}

/// `RegisterWindowMessageA("FlexNet Route Change")`.
#[cfg(windows)]
pub fn register_route_change() -> u32 {
    use windows_sys::Win32::UI::WindowsAndMessaging::RegisterWindowMessageA;
    unsafe { RegisterWindowMessageA(c"FlexNet Route Change".as_ptr() as *const u8) }
}
#[cfg(not(windows))]
pub fn register_route_change() -> u32 {
    0
}

#[cfg(windows)]
mod win {
    use super::REGION_SIZE;
    use crate::mailbox;
    use std::ffi::CString;
    use std::sync::Mutex;
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Memory::{
        MapViewOfFile, OpenFileMappingA, UnmapViewOfFile, MEMORY_MAPPED_VIEW_ADDRESS,
    };
    use windows_sys::Win32::System::Threading::{ReleaseMutex, WaitForSingleObject, INFINITE};
    use windows_sys::Win32::System::WindowsProgramming::OpenMutexA;

    const FILE_MAP_WRITE: u32 = 0x0002;
    const MUTEX_ALL_ACCESS: u32 = 0x001F_0001;

    /// The mapped view for one server instance (connection generation).
    struct View {
        generation: u64,
        map: HANDLE,
        view: *mut u8,
    }
    unsafe impl Send for View {}
    static VIEW: Mutex<Option<View>> = Mutex::new(None);

    /// The route region of the connected server, mapped once per connection
    /// generation (a restarted server has a new section).
    pub fn region() -> Option<&'static mut [u8]> {
        if !mailbox::ensure_connected() {
            return None;
        }
        let (profile, generation) = mailbox::connection()?;
        let mut g = VIEW.lock().unwrap_or_else(|e| e.into_inner());
        if g.as_ref().map(|v| v.generation) != Some(generation) {
            if let Some(old) = g.take() {
                unsafe {
                    UnmapViewOfFile(MEMORY_MAPPED_VIEW_ADDRESS {
                        Value: old.view as _,
                    });
                    CloseHandle(old.map);
                }
            }
            let name = CString::new(profile.routes).ok()?;
            unsafe {
                let map = OpenFileMappingA(FILE_MAP_WRITE, 0, name.as_ptr() as *const u8);
                if map.is_null() {
                    crate::log::line(&format!(
                        "axr: route section {:?} not found",
                        profile.routes
                    ));
                    return None;
                }
                let view = MapViewOfFile(map, FILE_MAP_WRITE, 0, 0, REGION_SIZE);
                if view.Value.is_null() {
                    CloseHandle(map);
                    return None;
                }
                crate::log::line(&format!("axr: mapped route section {:?}", profile.routes));
                *g = Some(View {
                    generation,
                    map,
                    view: view.Value as *mut u8,
                });
            }
        }
        let v = g.as_ref()?;
        Some(unsafe { std::slice::from_raw_parts_mut(v.view, REGION_SIZE) })
    }

    pub fn with_locked<R>(before: impl FnOnce(), f: impl FnOnce(&mut [u8]) -> R) -> Option<R> {
        let region = region()?;
        let (profile, _) = mailbox::connection()?;
        let name = CString::new(profile.route_mutex).ok()?;
        unsafe {
            let m = OpenMutexA(MUTEX_ALL_ACCESS, 0, name.as_ptr() as *const u8);
            if m.is_null() {
                return None;
            }
            before();
            WaitForSingleObject(m, INFINITE);
            let r = f(region);
            ReleaseMutex(m);
            CloseHandle(m);
            Some(r)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 7-byte internal form: 6 chars space-padded + `0x30|ssid`.
    fn c(s: &str) -> [u8; 7] {
        let (name, ssid) = match s.split_once('-') {
            Some((n, x)) => (n, x.parse::<u8>().unwrap()),
            None => (s, 0),
        };
        let mut o = [b' '; 7];
        o[..name.len()].copy_from_slice(name.as_bytes());
        o[6] = 0x30 | ssid;
        o
    }
    fn port(p: u8) -> [u8; 7] {
        [p, 0, 0, 0, 0, 0, 0]
    }
    fn region(n: usize) -> Vec<u8> {
        vec![0u8; HEADER_LEN + n * REC_LEN]
    }
    fn dests(r: &[u8]) -> Vec<[u8; 7]> {
        (0..count(r) as i32)
            .map(|i| {
                let o = rec_at(r, i).unwrap();
                r[o..o + 7].try_into().unwrap()
            })
            .collect()
    }

    /// The chain from the `AXR.FPR` sample (analysis repo `router-axr.md` §2.2):
    /// OE6PKF-2 → OE6XSR-9 → DB0ANP → DB0TTM → port 1.
    fn sample() -> Vec<u8> {
        let mut r = region(16);
        for (d, n, t) in [
            ("DB0TTM", port(1), MANUAL),
            ("DB0ANP", c("DB0TTM"), LEARNED),
            ("OE6XSR-9", c("DB0ANP"), LEARNED),
            ("OE6PKF-2", c("OE6XSR-9"), LEARNED),
            ("DB0AAB", c("DB0TTM"), MANUAL),
        ] {
            store_entry(&mut r, &c(d), &n, t, 0, 1000);
        }
        r
    }

    #[test]
    fn insert_keeps_sorted_and_counts() {
        let r = sample();
        assert_eq!(count(&r), 5);
        let d = dests(&r);
        let mut s = d.clone();
        s.sort();
        assert_eq!(d, s, "sorted by destination");
        assert_eq!(change(&r), 5, "one change per insert");
    }

    #[test]
    fn lookup_is_exact_in_both_modes() {
        let r = sample();
        assert!(find_exact(&r, &c("OE6XSR-9")).is_some());
        assert!(find_exact(&r, &c("OE6XSR-3")).is_none());
        // (binary) mode 1 does not fall back to another SSID.
        assert!(find_fuzzy(&r, &c("OE6XSR-3")).is_none());
        assert!(find_fuzzy(&r, &c("OE6XSR-9")).is_some());
    }

    #[test]
    fn store_entry_merge_rules() {
        let mut r = sample();
        let o = find_exact(&r, &c("DB0TTM")).unwrap();
        r[o + R_TYPE] = PERMANENT;
        let before = change(&r);
        store_entry(&mut r, &c("DB0TTM"), &c("DB0XXX"), LEARNED, 0, 2000);
        assert_eq!(
            &r[o + R_NB..o + R_NB + 7],
            &port(1),
            "learned never beats permanent"
        );
        assert_eq!(change(&r), before);
        // Same neighbour, hop 0: no change.
        let o = find_exact(&r, &c("DB0ANP")).unwrap();
        store_entry(&mut r, &c("DB0ANP"), &c("DB0TTM"), LEARNED, 0, 3000);
        assert_eq!(rd32(&r, o + R_TIME), 1000);
        // New neighbour: updated, stamped, counted, hop-1 stored.
        store_entry(&mut r, &c("DB0ANP"), &c("DB0AAB"), LEARNED, 3, 4000);
        assert_eq!(&r[o + R_NB..o + R_NB + 7], &c("DB0AAB"));
        assert_eq!(r[o + R_HOP], 2);
        assert_eq!(rd32(&r, o + R_TIME), 4000);
        assert_eq!(change(&r), before + 1);
    }

    #[test]
    fn new_record_hop_metric_only_for_hop_2() {
        let mut r = region(4);
        store_entry(&mut r, &c("N0AAA"), &port(0), LEARNED, 2, 1);
        store_entry(&mut r, &c("N0BBB"), &port(0), LEARNED, 3, 1);
        let a = find_exact(&r, &c("N0AAA")).unwrap();
        let b = find_exact(&r, &c("N0BBB")).unwrap();
        assert_eq!((r[a + R_HOP], r[b + R_HOP]), (1, 0));
    }

    #[test]
    fn build_route_walks_the_chain_nearest_first() {
        let r = sample();
        let o = find_exact(&r, &c("OE6PKF-2")).unwrap();
        let rec = r[o..o + REC_LEN].to_vec();
        let mut out = [0xccu8; 96];
        assert_eq!(build_route(&r, &mut out, &c("N0PAX"), &rec, false), 1);
        assert_eq!(&out[0..7], &c("OE6PKF-2"));
        assert_eq!(&out[7..14], &c("N0PAX"));
        assert_eq!(out[0x0e], 3);
        assert_eq!(&out[0x28..0x2f], &c("DB0TTM"), "nearest hop first");
        assert_eq!(&out[0x2f..0x36], &c("DB0ANP"));
        assert_eq!(&out[0x36..0x3d], &c("OE6XSR-9"));
        assert_eq!((out[0x10], out[0x11], out[0x0f]), (1, 1, 0));
        // Node mode: port 0x10.
        assert_eq!(build_route(&r, &mut out, &c("N0PAX"), &rec, true), 1);
        assert_eq!(out[0x10], 0x10);
    }

    #[test]
    fn frame_update_prepends_hops_until_a_port() {
        let r = sample();
        let mut fr = [0u8; 96];
        fr[0..7].copy_from_slice(&c("OE6XSR-9"));
        assert_eq!(frame_update(&r, &mut fr), 1);
        assert_eq!(fr[0x0e], 2);
        assert_eq!(&fr[0x28..0x2f], &c("DB0TTM"));
        assert_eq!(&fr[0x2f..0x36], &c("DB0ANP"));
        assert_eq!(fr[0x10], 1);
        let mut unknown = [0u8; 96];
        unknown[0..7].copy_from_slice(&c("N0ZZZ"));
        assert_eq!(frame_update(&r, &mut unknown), 1);
        assert_eq!(unknown[0x0e], 0);
    }

    #[test]
    fn kill_repairs_and_compacts() {
        let mut r = sample();
        kill(&mut r, &c("DB0ANP"));
        assert_eq!(count(&r), 4);
        assert!(find_exact(&r, &c("DB0ANP")).is_none());
        let o = find_exact(&r, &c("OE6XSR-9")).unwrap();
        assert_eq!(
            &r[o + R_NB..o + R_NB + 7],
            &c("DB0TTM"),
            "routes via the killed one's neighbour"
        );
        let d = dests(&r);
        let mut s = d.clone();
        s.sort();
        assert_eq!(d, s);
    }

    #[test]
    fn store_route_learns_a_digipeated_path() {
        let mut r = region(8);
        // A received frame: peer N0ABC-3 via digis N0DIG-2*, N0DIG-3 (1 repeated), port 0.
        let mut fr = [0u8; 96];
        fr[0..7].copy_from_slice(&c("N0ABC-3"));
        fr[7..14].copy_from_slice(&c("N0PAX"));
        fr[0x0e] = 2;
        fr[0x0f] = 1;
        fr[0x28..0x2f].copy_from_slice(&c("N0DIG-2"));
        fr[0x2f..0x36].copy_from_slice(&c("N0DIG-3"));
        store_route(&mut r, &fr, 0, LEARNED, 0, false, 7);
        // dir 0: N0ABC-3 via N0DIG-3 (the last, unrepeated digi); N0DIG-3 via port 0.
        let a = find_exact(&r, &c("N0ABC-3")).unwrap();
        assert_eq!(&r[a + R_NB..a + R_NB + 7], &c("N0DIG-3"));
        let d = find_exact(&r, &c("N0DIG-3")).unwrap();
        assert_eq!(&r[d + R_NB..d + R_NB + 7], &port(0));
        assert_eq!(count(&r), 2);
    }

    #[test]
    fn insert_memmove_length_is_truncated_to_16_bits() {
        // 1400 records ahead of the insert point: 1400 * 49 = 68600 > 65535.
        let n = 1400;
        let mut r = region(n + 1);
        for i in 0..n {
            let name = format!("Z{:05}", i);
            let mut rec = [0u8; REC_LEN];
            rec[..6].copy_from_slice(name.as_bytes());
            rec[6] = 0x30;
            let o = HEADER_LEN + i * REC_LEN;
            r[o..o + REC_LEN].copy_from_slice(&rec);
        }
        wr32(&mut r, OFF_COUNT, n as u32);
        let mut first = [0u8; REC_LEN];
        first[..7].copy_from_slice(&c("A0AAA"));
        insert(&mut r, &first);
        assert_eq!(count(&r), n as u32 + 1);
        // Only (68600 & 0xffff) = 3064 bytes moved: the tail was not shifted.
        let last = HEADER_LEN + n * REC_LEN;
        assert_eq!(
            &r[last..last + 6],
            &[0u8; 6],
            "(binary) original loses the tail"
        );
    }
}
