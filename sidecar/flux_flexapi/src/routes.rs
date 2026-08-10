//! The `flexnet_routes` shared region that FlexNet's **axroute** plugin reads
//! (via Flxapi32's `axr_*` functions, which map the region directly — not the
//! mailbox). Layout verified in the analysis project's `router-axr.md`:
//!
//! * 12-byte header: `[0..4]` reserved, `[4..8]` **change/generation counter**
//!   (axr_chk polls it), `[8..12]` **route count** (axr_cnt).
//! * then a **record array**, stride **49**, kept **sorted by destination
//!   callsign** (axr_* binary-search it).
//!
//! 49-byte record: `[0..7]` dest call (7-byte internal form), `[7..14]` neighbour
//! call — or a **port number** when `[7] < 0x10`, `[15]` hop metric, `[36..40]`
//! Unix timestamp, `[48]` route type (2/3/4). Other bytes are volatile/reserved.

use crate::callsign;

/// Full region size: `0x25625C` = 12-byte header + 50 000 × 49-byte records.
pub const REGION_SIZE: usize = 0x0025_625C;
pub const HEADER_LEN: usize = 12;
pub const RECORD_LEN: usize = 49;
pub const MAX_RECORDS: usize = 50_000;

const OFF_CHANGE: usize = 0x04;
const OFF_COUNT: usize = 0x08;
const OFF_RECORDS: usize = 0x0C;

/// A route's next hop: a neighbour callsign, or a local port (0..15).
pub enum Neighbour {
    Call(String),
    Port(u8),
}

/// One AX.25 route for the axroute region.
pub struct Route {
    pub dest: String,
    pub neighbour: Neighbour,
    pub metric: u8,
    pub route_type: u8, // 2/3/4 (GUI "Type" column)
}

/// Write the header + sorted route records into `region` (must be at least
/// `HEADER_LEN + n*RECORD_LEN`; in production it's the mapped `REGION_SIZE`).
/// `change` is the generation counter (axr_chk polls it); `now` a Unix timestamp.
pub fn write_region(region: &mut [u8], routes: &[Route], change: u32, now: u32) {
    region[OFF_CHANGE..OFF_CHANGE + 4].copy_from_slice(&change.to_le_bytes());
    let n = routes.len().min(MAX_RECORDS);
    region[OFF_COUNT..OFF_COUNT + 4].copy_from_slice(&(n as u32).to_le_bytes());

    // axr_* binary-search by destination callsign → keep records sorted by it.
    let mut sorted: Vec<&Route> = routes.iter().take(n).collect();
    sorted.sort_by_key(|r| callsign::encode(&r.dest));

    for (i, r) in sorted.iter().enumerate() {
        let base = OFF_RECORDS + i * RECORD_LEN;
        let rec = &mut region[base..base + RECORD_LEN];
        rec[0..7].copy_from_slice(&callsign::encode(&r.dest));
        match &r.neighbour {
            Neighbour::Call(c) => rec[7..14].copy_from_slice(&callsign::encode(c)),
            Neighbour::Port(p) => rec[7] = *p & 0x0F, // < 0x10 marks a port
        }
        rec[15] = r.metric;
        rec[36..40].copy_from_slice(&now.to_le_bytes());
        rec[48] = r.route_type;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn region_size_matches_header_plus_records() {
        assert_eq!(REGION_SIZE, HEADER_LEN + MAX_RECORDS * RECORD_LEN);
    }

    #[test]
    fn writes_header_and_sorted_records() {
        let mut region = vec![0u8; HEADER_LEN + 3 * RECORD_LEN];
        let routes = vec![
            Route {
                dest: "DB0FBB".into(),
                neighbour: Neighbour::Call("DB0PR".into()),
                metric: 2,
                route_type: 3,
            },
            Route {
                dest: "DB0ABC".into(),
                neighbour: Neighbour::Port(1),
                metric: 1,
                route_type: 4,
            },
        ];
        write_region(&mut region, &routes, 7, 1000);

        assert_eq!(&region[4..8], &7u32.to_le_bytes(), "change counter");
        assert_eq!(&region[8..12], &2u32.to_le_bytes(), "count");

        // sorted: DB0ABC < DB0FBB → record 0 is DB0ABC (a port neighbour)
        let r0 = &region[12..12 + RECORD_LEN];
        assert_eq!(&r0[0..7], &callsign::encode("DB0ABC"));
        assert_eq!(r0[7], 1, "port neighbour marker (<0x10)");
        assert_eq!(r0[15], 1, "metric");
        assert_eq!(&r0[36..40], &1000u32.to_le_bytes(), "timestamp");
        assert_eq!(r0[48], 4, "route type");

        // record 1 is DB0FBB via the DB0PR callsign
        let r1 = &region[12 + RECORD_LEN..12 + 2 * RECORD_LEN];
        assert_eq!(&r1[0..7], &callsign::encode("DB0FBB"));
        assert_eq!(&r1[7..14], &callsign::encode("DB0PR"));
    }
}
