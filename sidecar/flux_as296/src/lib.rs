//! FluxNet's AS296 transport sidecar. See README.md.
//!
//! * `proto`: the PC <-> modem protocol (reports, config, status), pure.
//! * `msg`: the core <-> sidecar Port protocol.
//! * `engine`: open/configure, TX, RX demux, reopen; generic over a device trait.
//! * `hid`: the real modem through `hidapi`.
//! * `conflict`: the Windows check for a running original FlexNet kernel.
//! * `fake`: a loopback stand-in for end-to-end tests without hardware.
//! * `reader`: the reader thread that drains input reports while a write blocks.

pub mod conflict;
pub mod engine;
pub mod fake;
pub mod hid;
pub mod msg;
pub mod proto;
pub mod reader;
