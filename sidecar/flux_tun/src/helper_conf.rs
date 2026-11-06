//! The macOS helper's configuration file (`/etc/fluxnet/tun.conf`).
//!
//! `flux_tun_helper` is setuid root, so it takes nothing from its caller: the
//! address, MTU and routes of the `utun` it creates come only from this file,
//! which the installer writes and which must belong to root and be writable by
//! root alone. One `key = value` per line, `#` starts a comment:
//!
//! ```text
//! address = 44.130.63.47     # the host's address on the utun (required)
//! peer    = 44.130.63.47     # the point-to-point peer (default: the address)
//! mtu     = 576              # default 576 (the RFC 791 minimum)
//! route   = 44.130.0.0/16    # a prefix to send to the radio; repeat as needed
//! ```

use std::net::Ipv4Addr;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HelperConf {
    pub address: Ipv4Addr,
    pub peer: Ipv4Addr,
    pub mtu: u16,
    pub routes: Vec<(Ipv4Addr, u8)>,
}

/// The file the helper reads. Fixed at build time: never from the environment.
pub const PATH: &str = "/etc/fluxnet/tun.conf";

pub fn parse(text: &str) -> Result<HelperConf, String> {
    let mut address = None;
    let mut peer = None;
    let mut mtu = 576u16;
    let mut routes = Vec::new();
    for (i, raw) in text.lines().enumerate() {
        let line = raw.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        let at = || format!("line {}", i + 1);
        let (k, v) = line
            .split_once('=')
            .ok_or_else(|| format!("{}: expected key = value", at()))?;
        let (k, v) = (k.trim(), v.trim());
        match k {
            "address" => address = Some(addr(v).map_err(|e| format!("{}: {e}", at()))?),
            "peer" => peer = Some(addr(v).map_err(|e| format!("{}: {e}", at()))?),
            "mtu" => {
                mtu = v
                    .parse()
                    .ok()
                    .filter(|m| (68..=65535).contains(m))
                    .ok_or_else(|| format!("{}: mtu {v:?} is not 68..65535", at()))?
            }
            "route" => routes.push(prefix(v).map_err(|e| format!("{}: {e}", at()))?),
            _ => return Err(format!("{}: unknown key {k:?}", at())),
        }
    }
    let address = address.ok_or("no address")?;
    Ok(HelperConf {
        address,
        peer: peer.unwrap_or(address),
        mtu,
        routes,
    })
}

fn addr(v: &str) -> Result<Ipv4Addr, String> {
    v.parse()
        .map_err(|_| format!("{v:?} is not an IPv4 address"))
}

/// `a.b.c.d/len` (host bits must be zero) or a bare address (`/32`).
pub fn prefix(v: &str) -> Result<(Ipv4Addr, u8), String> {
    let (a, len) = match v.split_once('/') {
        Some((a, l)) => (
            a,
            l.parse::<u8>()
                .map_err(|_| format!("bad length in {v:?}"))?,
        ),
        None => (v, 32),
    };
    if len > 32 {
        return Err(format!("prefix length in {v:?} > 32"));
    }
    let a = addr(a)?;
    let mask = if len == 0 { 0 } else { u32::MAX << (32 - len) };
    if u32::from(a) & !mask != 0 {
        return Err(format!("{v:?} has host bits set"));
    }
    Ok((a, len))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_a_full_file() {
        let c = parse(
            "# FluxNet\naddress = 44.130.63.47\nmtu = 256  # radio\nroute = 44.130.0.0/16\nroute = 44.131.5.1\n",
        )
        .unwrap();
        assert_eq!(c.address, Ipv4Addr::new(44, 130, 63, 47));
        assert_eq!(c.peer, c.address);
        assert_eq!(
            c.routes,
            vec![
                (Ipv4Addr::new(44, 130, 0, 0), 16),
                (Ipv4Addr::new(44, 131, 5, 1), 32)
            ]
        );
    }

    #[test]
    fn rejects_what_it_does_not_understand() {
        assert!(parse("").is_err());
        assert!(parse("address = 44.0.0.1\nfoo = 1").is_err());
        assert!(parse("address = 44.0.0.1\nroute = 44.130.0.1/16").is_err());
        assert!(parse("address = 44.0.0.1\nroute = 44.0.0.0/33").is_err());
        assert!(parse("address = 44.0.0.1\nmtu = 20").is_err());
        assert!(parse("address 44.0.0.1").is_err());
        assert!(parse("address = ::1").is_err());
    }
}
