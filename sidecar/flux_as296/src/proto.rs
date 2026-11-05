//! The PC <-> modem protocol of the AS296, as pure functions.
//!
//! Source: the analysis repo's `doc/channel-as296.md` §5 (the Windows driver
//! `as296.dll` v0.4a, verified in disassembly and Ghidra), cross-checked with
//! `doc/driver-linux-as296.md` §2 (the facts only). In short:
//!
//! * The link is a **USB HID** device. Every input and output report is 8
//!   bytes, report ID 0 (no report IDs). The configuration is a 9-byte feature
//!   report (ID 0 + 8 bytes).
//! * The data on it is **RMNC CRC-KISS** (`C0 20 <escaped AX.25> <CRC hi> <CRC
//!   lo> C0`), cut into 8-byte reports; the last one is padded with `C0`. The
//!   KISS framing itself is done by the core (`FluxChannel.KISS`, `:rmnc`); this
//!   module only moves the byte stream.
//! * The modem interleaves 8-byte **status reports** `C0 21 ?? VV SS ?? ?? C0`
//!   into its input stream.
//!
//! Hardware-dependent facts are marked _TODO: verify_ where they are used.

/// AATiS USB vendor ID. Whether it is a USB-IF assigned ID is unknown
/// (channel-as296.md §7, hw-as296.md §1): _TODO: verify_.
pub const VID: u16 = 0x7355;
/// AS296 product ID (the only one `as296.dll` accepts).
pub const PID_AS296: u16 = 0x0296;
/// AS607 product ID. Only the Linux driver accepts it, with the same protocol in
/// its code; the AS607 itself is **untested** (driver-linux-as296.md §1).
pub const PID_AS607: u16 = 0x0607;

pub const FEND: u8 = 0xC0;
pub const FESC: u8 = 0xDB;
pub const TFEND: u8 = 0xDC;
pub const TFESC: u8 = 0xDD;

/// Payload bytes per HID input/output report.
pub const REPORT_LEN: usize = 8;
/// A report as handed to the HID API: report ID 0, then the payload.
pub type OutReport = [u8; REPORT_LEN + 1];

/// Status bits (byte 4 of the status payload). Bits 2 and 3 are what
/// `as296.dll` maps to `ch_state` 0x10/0x20; DCD/PTT is the reading of both
/// drivers but not independently proven: _TODO: verify_ on hardware.
pub const STATUS_DCD: u8 = 0x04;
pub const STATUS_PTT: u8 = 0x08;
/// "Modem not ready" (Linux driver, firmware 1.0g and later; `as296.dll`
/// predates it and ignores it). Honoured as not-ready: _TODO: verify_.
pub const STATUS_BUSY: u8 = 0x02;

/// The seven modes of `as296.dll` (`Mode` registry value 0..6, channel-as296.md
/// §3). The numbering is the one both drivers send on the wire.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    /// TX/RX 9k6 ("USB 9696"), the default.
    M9696 = 0,
    /// TX 9k6 / RX 1k2 ("USB 9612").
    M9612 = 1,
    /// TX 1k2 / RX 9k6 ("USB 1296").
    M1296 = 2,
    /// TX/RX 1k2 ("USB 1212").
    M1212 = 3,
    /// TX/RX 4k8 ("USB 4848"), firmware 1.0b and later (hw-as296.md §5.1).
    M4848 = 4,
    /// RX POCSAG 1k2 ("USB POCS"), receive only, firmware 1.0c and later.
    Pocs = 5,
    /// RX POCSAG inverted ("USB POCI"), receive only.
    Poci = 6,
}

/// A TX bit rate, which selects one of the three TX delays.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Rate {
    B9600,
    B4800,
    B1200,
}

impl Mode {
    pub fn from_u8(m: u8) -> Option<Mode> {
        Some(match m {
            0 => Mode::M9696,
            1 => Mode::M9612,
            2 => Mode::M1296,
            3 => Mode::M1212,
            4 => Mode::M4848,
            5 => Mode::Pocs,
            6 => Mode::Poci,
            _ => return None,
        })
    }

    /// The TX rate (`as296.dll` cmd 0x13/0x15/0x16), or `None` for the
    /// receive-only POCSAG modes.
    pub fn tx_rate(self) -> Option<Rate> {
        match self {
            Mode::M9696 | Mode::M9612 => Some(Rate::B9600),
            Mode::M1296 | Mode::M1212 => Some(Rate::B1200),
            Mode::M4848 => Some(Rate::B4800),
            Mode::Pocs | Mode::Poci => None,
        }
    }

    pub fn is_pocsag(self) -> bool {
        self.tx_rate().is_none()
    }
}

/// The three TX delays, in 10 ms units (the `TxD9600`/`TxD4800`/`TxD1200`
/// registry values; `as296.dll` defaults 12/16/25).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TxDelays {
    pub t9600: u8,
    pub t4800: u8,
    pub t1200: u8,
}

impl Default for TxDelays {
    fn default() -> Self {
        TxDelays {
            t9600: 12,
            t4800: 16,
            t1200: 25,
        }
    }
}

impl TxDelays {
    pub fn for_rate(&self, r: Rate) -> u8 {
        match r {
            Rate::B9600 => self.t9600,
            Rate::B4800 => self.t4800,
            Rate::B1200 => self.t1200,
        }
    }
}

/// The 9-byte configuration feature report sent after every open
/// (channel-as296.md §5.4; identical bytes in both drivers for modes 0-4):
///
/// | byte | modes 0-4      | POCSAG (5, 6)     |
/// |-----:|----------------|-------------------|
/// | 0    | `00` report ID | `00`              |
/// | 1    | `0x10 \| mode` | `0x30 \| (mode-5)`|
/// | 2    | TxD9600        | 0                 |
/// | 3    | TxD1200        | 0                 |
/// | 4, 5 | `02`, `02`     | 0, 0              |
/// | 6    | TxD4800        | 0                 |
/// | 7    | `02`           | 0                 |
/// | 8    | `C0`           | `C0`              |
///
/// The three `02` bytes are constants in both drivers; their meaning is unknown
/// (the Linux source labels them "rxd96/rxd12/rxd48"): _TODO: verify_ on
/// hardware with `00`/`01`/`02`/`FF`.
pub fn config_report(mode: Mode, txd: TxDelays) -> OutReport {
    let m = mode as u8;
    if mode.is_pocsag() {
        [0x00, 0x30 | (m - 5), 0, 0, 0, 0, 0, 0, FEND]
    } else {
        [
            0x00,
            0x10 | m,
            txd.t9600,
            txd.t1200,
            0x02,
            0x02,
            txd.t4800,
            0x02,
            FEND,
        ]
    }
}

/// The KISS TXDELAY command `C0 01 <txd> C0` as one report, the escape applied
/// and the rest filled with `C0` (channel-as296.md §5.5: `as296.dll` sends
/// exactly this before a frame whose TX delay differs from the last one sent).
pub fn txdelay_report(txd: u8) -> OutReport {
    let mut r = [FEND; REPORT_LEN + 1];
    r[0] = 0x00;
    r[1] = FEND;
    r[2] = 0x01;
    match txd {
        FEND => {
            r[3] = FESC;
            r[4] = TFEND;
        }
        FESC => {
            r[3] = FESC;
            r[4] = TFESC;
        }
        b => r[3] = b,
    }
    r
}

/// Cut a KISS byte stream into output reports: report ID 0 + 8 bytes each, the
/// last one padded with `C0` (channel-as296.md §5.1). The modem's deframer
/// swallows the extra FENDs. An empty stream gives no reports.
pub fn chunk(stream: &[u8]) -> Vec<OutReport> {
    stream
        .chunks(REPORT_LEN)
        .map(|c| {
            let mut r = [FEND; REPORT_LEN + 1];
            r[0] = 0x00;
            r[1..1 + c.len()].copy_from_slice(c);
            r
        })
        .collect()
}

/// What an 8-byte input report is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Inbound {
    /// A status report `C0 21 ?? VV SS ?? ?? C0`. Both drivers test bytes 0, 1
    /// and 7 only. `version` is the firmware version byte (`as296.dll` stores it
    /// as `Version`); the other bytes are kept raw. Linux reads byte 2 as a
    /// "device address" (comment only) and byte 5 as a resync counter when the
    /// version is above 5; neither is used here: _TODO: verify_.
    Status {
        version: u8,
        status: u8,
        raw: [u8; 8],
    },
    /// Part of the KISS byte stream.
    Data([u8; 8]),
}

pub fn classify(p: &[u8; REPORT_LEN]) -> Inbound {
    if p[0] == FEND && p[1] == 0x21 && p[7] == FEND {
        Inbound::Status {
            version: p[3],
            status: p[4],
            raw: *p,
        }
    } else {
        Inbound::Data(*p)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(s: &str) -> Vec<u8> {
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect()
    }

    #[test]
    fn config_report_per_mode() {
        let t = TxDelays::default();
        // Modes 0-4: 0x10|mode, TxD9600, TxD1200, 02, 02, TxD4800, 02, C0.
        for (m, b1) in [(0u8, 0x10u8), (1, 0x11), (2, 0x12), (3, 0x13), (4, 0x14)] {
            let r = config_report(Mode::from_u8(m).unwrap(), t);
            assert_eq!(r, [0, b1, 12, 25, 2, 2, 16, 2, 0xC0], "mode {m}");
        }
        // POCSAG: 0x30|(mode-5), all parameters 0.
        assert_eq!(
            config_report(Mode::Pocs, t),
            [0, 0x30, 0, 0, 0, 0, 0, 0, 0xC0]
        );
        assert_eq!(
            config_report(Mode::Poci, t),
            [0, 0x31, 0, 0, 0, 0, 0, 0, 0xC0]
        );
        // The TX delays land in their own slots.
        let t = TxDelays {
            t9600: 1,
            t4800: 2,
            t1200: 3,
        };
        assert_eq!(
            config_report(Mode::M9696, t),
            [0, 0x10, 1, 3, 2, 2, 2, 2, 0xC0]
        );
        assert_eq!(Mode::from_u8(7), None);
    }

    #[test]
    fn tx_rates_follow_the_dll_table() {
        use Rate::*;
        let want = [
            Some(B9600),
            Some(B9600),
            Some(B1200),
            Some(B1200),
            Some(B4800),
            None,
            None,
        ];
        for (m, w) in want.iter().enumerate() {
            assert_eq!(Mode::from_u8(m as u8).unwrap().tx_rate(), *w, "mode {m}");
        }
    }

    #[test]
    fn txdelay_report_is_kiss_cmd_1_escaped_and_c0_filled() {
        assert_eq!(
            txdelay_report(12),
            [0, 0xC0, 0x01, 12, 0xC0, 0xC0, 0xC0, 0xC0, 0xC0]
        );
        assert_eq!(
            txdelay_report(0xC0),
            [0, 0xC0, 0x01, 0xDB, 0xDC, 0xC0, 0xC0, 0xC0, 0xC0]
        );
        assert_eq!(
            txdelay_report(0xDB),
            [0, 0xC0, 0x01, 0xDB, 0xDD, 0xC0, 0xC0, 0xC0, 0xC0]
        );
    }

    #[test]
    fn chunking_pads_the_last_report_with_c0() {
        assert!(chunk(&[]).is_empty());
        assert_eq!(
            chunk(&[1, 2, 3]),
            vec![[0, 1, 2, 3, 0xC0, 0xC0, 0xC0, 0xC0, 0xC0]]
        );
        let s: Vec<u8> = (1..=8).collect();
        assert_eq!(chunk(&s), vec![[0, 1, 2, 3, 4, 5, 6, 7, 8]]);
        let s: Vec<u8> = (1..=9).collect();
        let c = chunk(&s);
        assert_eq!(c.len(), 2);
        assert_eq!(c[1], [0, 9, 0xC0, 0xC0, 0xC0, 0xC0, 0xC0, 0xC0, 0xC0]);
        assert!(c.iter().all(|r| r[0] == 0), "report ID 0");
    }

    /// Every RMNC `kiss_frame` vector survives chunking: the payloads, joined,
    /// are the frame followed only by `C0` fill, which a KISS deframer reads as
    /// empty frames. (The CRC bytes are part of the frame, so they are carried
    /// unchanged.)
    #[test]
    fn rmnc_vectors_survive_chunking() {
        let doc: serde_json::Value = serde_json::from_str(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../test/vectors/kiss.json"
        )))
        .unwrap();
        let mut n = 0;
        for v in doc["vectors"].as_array().unwrap() {
            if v["func"] != "kiss_frame" || v["in"]["crc"] != "rmnc" {
                continue;
            }
            let frame = hex(v["out"]["frame_hex"].as_str().unwrap());
            let joined: Vec<u8> = chunk(&frame).iter().flat_map(|r| r[1..].to_vec()).collect();
            assert_eq!(&joined[..frame.len()], &frame[..], "{}", v["name"]);
            assert!(joined[frame.len()..].iter().all(|&b| b == FEND));
            assert_eq!(joined.len() % REPORT_LEN, 0);
            assert!(joined.len() - frame.len() < REPORT_LEN);
            n += 1;
        }
        assert!(n >= 5, "only {n} RMNC frame vectors");
    }

    #[test]
    fn status_reports_are_recognised_by_bytes_0_1_7() {
        let s = [0xC0, 0x21, 0x07, 0x05, 0x0C, 0x00, 0x00, 0xC0];
        assert_eq!(
            classify(&s),
            Inbound::Status {
                version: 5,
                status: 0x0C,
                raw: s
            }
        );
        // An RMNC data frame starts C0 20, never C0 21.
        let d = [0xC0, 0x20, 0x88, 0x84, 0x60, 0x86, 0x90, 0xC0];
        assert_eq!(classify(&d), Inbound::Data(d));
        // Byte 7 must be C0.
        let d = [0xC0, 0x21, 0, 5, 4, 0, 0, 0x00];
        assert_eq!(classify(&d), Inbound::Data(d));
    }
}
