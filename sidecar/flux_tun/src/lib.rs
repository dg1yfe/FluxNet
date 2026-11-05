//! FluxNet's TUN sidecar. See README.md.
//!
//! * `msg`: the core <-> sidecar Port protocol.
//! * `tun`: the OS TUN backends (Linux now; others report "unsupported").

pub mod msg;
pub mod tun;
