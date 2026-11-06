//! FluxNet's TUN sidecar. See README.md.
//!
//! * `msg`: the core <-> sidecar Port protocol.
//! * `tun`: the OS TUN backends (Linux, macOS, Windows).
//! * `helper_conf`: the macOS helper's root-owned configuration file.

pub mod helper_conf;
pub mod msg;
pub mod tun;
