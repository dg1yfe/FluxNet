//! The core <-> sidecar messages (README "Port protocol").
//!
//! Framing is the Erlang Port's `packet: 4`: a 4-byte big-endian length, then
//! the body. The body's first byte is the tag. Integers are big-endian.

use crate::proto::{Mode, TxDelays};

/// Which device to open, beyond VID/PID.
#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub enum Select {
    /// The first matching device (what `as296.dll` does).
    #[default]
    First,
    /// The device with this USB serial-number string.
    Serial(String),
    /// The device at this OS HID path (`/dev/hidrawN`, an IOService path, or
    /// a Windows device-interface path).
    Path(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Config {
    pub mode: Mode,
    pub txd: TxDelays,
    pub vid: u16,
    pub pid: u16,
    pub select: Select,
    /// The station runs its own `flux_flexapi`, so a `FlexNet-Controller`
    /// mutex may be ours (see `conflict`).
    pub own_shim: bool,
    /// Refuse to open the modem while an original FlexNet kernel runs.
    pub refuse_on_flexnet: bool,
}

/// core -> sidecar
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum In {
    /// `01 mode txd9600 txd4800 txd1200 vid:u16 pid:u16 flags sel_kind sel_len:u16 sel`
    /// flags: bit 0 own_shim, bit 1 refuse_on_flexnet. sel_kind: 0 first,
    /// 1 serial, 2 path. (Re)opens the device.
    Config(Config),
    /// `02 <KISS bytes>`: one already-framed RMNC KISS frame.
    Tx(Vec<u8>),
    /// `03 txd9600 txd4800 txd1200`
    SetTxd(TxDelays),
}

/// Result of one `Tx`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TxResult {
    Ok = 0,
    /// The modem reported "not ready" (status bit 0x02); nothing was sent.
    Busy = 1,
    /// A write failed; the device is being reopened.
    Error = 2,
    /// A POCSAG mode: receive only.
    ReceiveOnly = 3,
    /// No device open.
    NoDevice = 4,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeviceState {
    Down = 0,
    Up = 1,
    /// Not opened because an original FlexNet kernel runs (refuse mode).
    Refused = 2,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Level {
    Info = 0,
    Warning = 1,
    Error = 2,
}

/// sidecar -> core
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Out {
    /// `81 <bytes>`: received KISS stream bytes (status reports removed, `C0`
    /// fill kept).
    Rx(Vec<u8>),
    /// `82 version status <raw 8>`
    Status {
        version: u8,
        status: u8,
        raw: [u8; 8],
    },
    /// `83 state <utf-8 info>`
    Device(DeviceState, String),
    /// `84 result`
    TxDone(TxResult),
    /// `85 level <utf-8 text>`: for the core's Logger.
    Log(Level, String),
}

#[derive(Debug, PartialEq, Eq)]
pub struct BadMsg(pub String);

fn bad(s: &str) -> BadMsg {
    BadMsg(s.to_string())
}

pub fn decode(body: &[u8]) -> Result<In, BadMsg> {
    let (&tag, rest) = body.split_first().ok_or_else(|| bad("empty message"))?;
    match tag {
        0x01 => {
            if rest.len() < 12 {
                return Err(bad("CONFIG too short"));
            }
            let mode = Mode::from_u8(rest[0]).ok_or_else(|| bad("CONFIG: mode > 6"))?;
            let txd = TxDelays {
                t9600: rest[1],
                t4800: rest[2],
                t1200: rest[3],
            };
            let vid = u16::from_be_bytes([rest[4], rest[5]]);
            let pid = u16::from_be_bytes([rest[6], rest[7]]);
            let flags = rest[8];
            let kind = rest[9];
            let len = u16::from_be_bytes([rest[10], rest[11]]) as usize;
            let sel = rest
                .get(12..12 + len)
                .ok_or_else(|| bad("CONFIG: selector truncated"))?;
            let sel =
                String::from_utf8(sel.to_vec()).map_err(|_| bad("CONFIG: selector not UTF-8"))?;
            let select = match kind {
                0 => Select::First,
                1 => Select::Serial(sel),
                2 => Select::Path(sel),
                _ => return Err(bad("CONFIG: unknown selector kind")),
            };
            Ok(In::Config(Config {
                mode,
                txd,
                vid,
                pid,
                select,
                own_shim: flags & 1 != 0,
                refuse_on_flexnet: flags & 2 != 0,
            }))
        }
        0x02 => Ok(In::Tx(rest.to_vec())),
        0x03 => match rest {
            [a, b, c] => Ok(In::SetTxd(TxDelays {
                t9600: *a,
                t4800: *b,
                t1200: *c,
            })),
            _ => Err(bad("SET_TXD needs 3 bytes")),
        },
        t => Err(BadMsg(format!("unknown tag {t:#04x}"))),
    }
}

pub fn encode(m: &Out) -> Vec<u8> {
    match m {
        Out::Rx(b) => [&[0x81][..], b].concat(),
        Out::Status {
            version,
            status,
            raw,
        } => [&[0x82, *version, *status][..], raw].concat(),
        Out::Device(s, info) => [&[0x83, *s as u8][..], info.as_bytes()].concat(),
        Out::TxDone(r) => vec![0x84, *r as u8],
        Out::Log(l, t) => [&[0x85, *l as u8][..], t.as_bytes()].concat(),
    }
}

/// Encode a `Config` as the core does (for tests and the loopback mode).
pub fn encode_config(c: &Config) -> Vec<u8> {
    let (kind, sel) = match &c.select {
        Select::First => (0u8, ""),
        Select::Serial(s) => (1, s.as_str()),
        Select::Path(s) => (2, s.as_str()),
    };
    let mut v = vec![0x01, c.mode as u8, c.txd.t9600, c.txd.t4800, c.txd.t1200];
    v.extend(c.vid.to_be_bytes());
    v.extend(c.pid.to_be_bytes());
    v.push(c.own_shim as u8 | (c.refuse_on_flexnet as u8) << 1);
    v.push(kind);
    v.extend((sel.len() as u16).to_be_bytes());
    v.extend(sel.as_bytes());
    v
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proto::{PID_AS296, VID};

    fn cfg(select: Select) -> Config {
        Config {
            mode: Mode::M1212,
            txd: TxDelays {
                t9600: 1,
                t4800: 2,
                t1200: 3,
            },
            vid: VID,
            pid: PID_AS296,
            select,
            own_shim: true,
            refuse_on_flexnet: false,
        }
    }

    #[test]
    fn config_round_trips() {
        for s in [
            Select::First,
            Select::Serial("A1".into()),
            Select::Path("/dev/hidraw3".into()),
        ] {
            let c = cfg(s);
            assert_eq!(decode(&encode_config(&c)), Ok(In::Config(c)));
        }
        let b = encode_config(&cfg(Select::First));
        assert_eq!(
            b,
            [1, 3, 1, 2, 3, 0x73, 0x55, 0x02, 0x96, 1, 0, 0, 0],
            "wire layout"
        );
    }

    #[test]
    fn bad_messages_are_rejected() {
        assert!(decode(&[]).is_err());
        assert!(decode(&[0x01, 0]).is_err());
        let mut b = encode_config(&cfg(Select::First));
        b[1] = 7;
        assert!(decode(&b).is_err(), "mode 7");
        assert!(decode(&[0x03, 1, 2]).is_err());
        assert!(decode(&[0x7f]).is_err());
        assert_eq!(decode(&[0x02, 0xC0, 0xC0]), Ok(In::Tx(vec![0xC0, 0xC0])));
    }

    #[test]
    fn out_encoding() {
        assert_eq!(encode(&Out::Rx(vec![1, 2])), [0x81, 1, 2]);
        assert_eq!(
            encode(&Out::Status {
                version: 5,
                status: 4,
                raw: [0xC0, 0x21, 0, 5, 4, 0, 0, 0xC0]
            }),
            [0x82, 5, 4, 0xC0, 0x21, 0, 5, 4, 0, 0, 0xC0]
        );
        assert_eq!(
            encode(&Out::Device(DeviceState::Up, "x".into())),
            [0x83, 1, b'x']
        );
        assert_eq!(encode(&Out::TxDone(TxResult::Busy)), [0x84, 1]);
        assert_eq!(
            encode(&Out::Log(Level::Warning, "w".into())),
            [0x85, 1, b'w']
        );
    }
}
