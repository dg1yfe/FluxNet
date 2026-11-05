//! The core <-> sidecar messages (README "Port protocol"). Framing is the
//! Erlang Port's `packet: 4`; the first body byte is the tag; integers are
//! big-endian.

/// core -> sidecar
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum In {
    /// `01 name_len:u8 name mtu:u16`: attach to the TUN device `name`; `mtu` is
    /// what the station expects (checked, not set, without privileges).
    Config { name: String, mtu: u16 },
    /// `02 <IPv4 datagram>`: write it to the TUN.
    Packet(Vec<u8>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Down = 0,
    Up = 1,
    Refused = 2,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct Stats {
    /// IPv4 datagrams read from the TUN and passed on.
    pub rx: u32,
    /// Datagrams written to the TUN.
    pub tx: u32,
    /// IPv6 packets read from the TUN and dropped (no AX.25 PID for IPv6).
    pub v6_dropped: u32,
    /// Other non-IPv4 packets dropped, in either direction.
    pub other_dropped: u32,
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
    /// `81 <IPv4 datagram>` read from the TUN.
    Packet(Vec<u8>),
    /// `82 state <utf-8 info>`
    State(State, String),
    /// `83 rx tx v6_dropped other_dropped` (u32 each)
    Stats(Stats),
    /// `85 level <utf-8 text>`
    Log(Level, String),
}

pub fn decode(body: &[u8]) -> Result<In, String> {
    match body.split_first() {
        Some((0x01, rest)) => {
            let (&n, rest) = rest.split_first().ok_or("CONFIG too short")?;
            let n = n as usize;
            if rest.len() != n + 2 {
                return Err("CONFIG length mismatch".into());
            }
            let name =
                String::from_utf8(rest[..n].to_vec()).map_err(|_| "CONFIG name not UTF-8")?;
            let mtu = u16::from_be_bytes([rest[n], rest[n + 1]]);
            Ok(In::Config { name, mtu })
        }
        Some((0x02, rest)) => Ok(In::Packet(rest.to_vec())),
        Some((t, _)) => Err(format!("unknown tag {t:#04x}")),
        None => Err("empty message".into()),
    }
}

pub fn encode(m: &Out) -> Vec<u8> {
    match m {
        Out::Packet(p) => [&[0x81][..], p].concat(),
        Out::State(s, info) => [&[0x82, *s as u8][..], info.as_bytes()].concat(),
        Out::Stats(s) => {
            let mut v = vec![0x83];
            for x in [s.rx, s.tx, s.v6_dropped, s.other_dropped] {
                v.extend(x.to_be_bytes());
            }
            v
        }
        Out::Log(l, t) => [&[0x85, *l as u8][..], t.as_bytes()].concat(),
    }
}

/// The IP version nibble of a packet, if any.
pub fn ip_version(p: &[u8]) -> Option<u8> {
    p.first().map(|b| b >> 4)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_and_packet_decode() {
        assert_eq!(
            decode(&[1, 3, b'f', b'x', b'0', 0x01, 0x00]),
            Ok(In::Config {
                name: "fx0".into(),
                mtu: 256
            })
        );
        assert!(decode(&[1, 3, b'f']).is_err());
        assert_eq!(decode(&[2, 0x45, 0]), Ok(In::Packet(vec![0x45, 0])));
        assert!(decode(&[9]).is_err());
        assert!(decode(&[]).is_err());
    }

    #[test]
    fn out_encoding() {
        assert_eq!(encode(&Out::Packet(vec![0x45])), [0x81, 0x45]);
        assert_eq!(encode(&Out::State(State::Up, "x".into())), [0x82, 1, b'x']);
        let s = Stats {
            rx: 1,
            tx: 2,
            v6_dropped: 3,
            other_dropped: 4,
        };
        assert_eq!(
            encode(&Out::Stats(s)),
            [0x83, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4]
        );
        assert_eq!(
            encode(&Out::Log(Level::Warning, "w".into())),
            [0x85, 1, b'w']
        );
        assert_eq!(ip_version(&[0x45]), Some(4));
        assert_eq!(ip_version(&[0x60]), Some(6));
        assert_eq!(ip_version(&[]), None);
    }
}
