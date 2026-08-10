//! The `Global\FlexNet IP Routes` shared region that FlexNet's **iprmgr** plugin
//! maps directly (verified in the analysis project's `ip-over-ax.md` §9 /
//! `gui-iprmgr.md`). iprmgr's `ipr(1)` probe **unloads** the plugin unless the
//! region exists *and* its version token (dword `[5]`, at `+0x14`) is `8` — so an
//! all-zero mapping is not enough; the header must be written.
//!
//! Header dwords: `[0]` capacity, `[1]` active count, `[2]` change generation
//! (the GUI polls this every 300 ms), `[3]` = 1, `[4]` add counter, `[5]` = 8
//! (version). Records begin at `+0x218`, stride `0x62` = 98 bytes.
//!
//! FluxNet does not yet run IP-over-AX.25, so the shim serves an **empty** table
//! (count 0); the 98-byte record layout is left for when that lands.

pub const HEADER_END: usize = 0x218; // records begin here
pub const RECORD_LEN: usize = 0x62; // 98 bytes
pub const VERSION: u32 = 8;
/// Spare record slots in the freshly-created (empty) region.
pub const BASE_CAPACITY: usize = 400;

const OFF_CAPACITY: usize = 0x00;
const OFF_COUNT: usize = 0x04;
const OFF_GENERATION: usize = 0x08;
const OFF_CONST1: usize = 0x0C; // writer stores literal 1
const OFF_ADD_COUNTER: usize = 0x10;
const OFF_VERSION: usize = 0x14;

/// Region byte size for `loaded` routes: `0x2DC + (loaded + 400) * 0x62`.
pub fn region_size(loaded: usize) -> usize {
    0x2DC + (loaded + BASE_CAPACITY) * RECORD_LEN
}

/// Write the region header. `capacity` is the number of record slots; `count` the
/// active routes (0 for the empty table). Sets the version token to 8 so iprmgr
/// keeps the region.
pub fn write_header(region: &mut [u8], capacity: u32, count: u32, generation: u32) {
    let put = |region: &mut [u8], off: usize, v: u32| {
        region[off..off + 4].copy_from_slice(&v.to_le_bytes());
    };
    put(region, OFF_CAPACITY, capacity);
    put(region, OFF_COUNT, count);
    put(region, OFF_GENERATION, generation);
    put(region, OFF_CONST1, 1);
    put(region, OFF_ADD_COUNTER, 0);
    put(region, OFF_VERSION, VERSION);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn region_size_formula() {
        assert_eq!(region_size(0), 0x2DC + BASE_CAPACITY * RECORD_LEN);
        assert_eq!(region_size(10), 0x2DC + 410 * RECORD_LEN);
    }

    #[test]
    fn header_sets_version_token_and_empty_count() {
        let mut region = vec![0u8; region_size(0)];
        write_header(&mut region, BASE_CAPACITY as u32, 0, 0);
        assert_eq!(
            &region[0x14..0x18],
            &8u32.to_le_bytes(),
            "version token (iprmgr gate)"
        );
        assert_eq!(&region[0x00..0x04], &400u32.to_le_bytes(), "capacity");
        assert_eq!(&region[0x04..0x08], &[0, 0, 0, 0], "count 0 = empty table");
        assert_eq!(&region[0x0C..0x10], &1u32.to_le_bytes(), "const 1");
    }
}
