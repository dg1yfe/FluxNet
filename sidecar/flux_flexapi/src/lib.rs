//! FlexNet client-API compatibility shim — library core.
//!
//! This crate reimplements the **server side** of the FlexNet API gateway (the
//! role played by `FLEXCTL.EXE` on NT-family Windows), so unmodified 32-bit
//! FlexNet applications — linked against the original `Flxapi32.dll` — talk to
//! the FluxNet core instead of the FlexNet kernel.
//!
//! The pieces:
//! * [`mailbox`] — the 1224-byte `FlexNet API RAM` request/reply record codec.
//! * [`protocol`] — command numbers + request/reply struct shapes.
//! * [`dispatch`] — decode a request, drive a [`CoreClient`], encode the reply.
//! * [`core`] — the bridge trait to the FluxNet core (+ an in-process mock).
//!
//! Everything here is pure and cross-platform, and unit-tested on any host. The
//! Windows named-object transport that feeds it lives in the binary
//! (`main.rs`, behind `cfg(windows)`).

pub mod bridge;
pub mod callsign;
pub mod core;
pub mod dispatch;
pub mod ip_routes;
pub mod mailbox;
pub mod names;
pub mod protocol;
pub mod routes;

pub use crate::bridge::{
    run_reader, run_reader_then, BridgedCore, NoNotify, Notify, SharedState, State, WriterActions,
};
pub use crate::core::{CoreClient, MockCore};
pub use crate::dispatch::{dispatch, serve_request, Reply};
pub use crate::mailbox::{MailboxView, MAILBOX_SIZE};

/// The exit status that tells the station Windows refused access (the `nt`
/// profile without the right to create `Global\\` objects).
pub const EXIT_ACCESS_DENIED: i32 = 77;

/// The exit status for a server that could not set up its objects.
pub fn setup_exit_code(error: &std::io::Error) -> i32 {
    if error.kind() == std::io::ErrorKind::PermissionDenied {
        EXIT_ACCESS_DENIED
    } else {
        1
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Error, ErrorKind};

    #[test]
    fn access_denied_has_its_own_exit_status() {
        let denied = Error::from(ErrorKind::PermissionDenied);
        assert_eq!(setup_exit_code(&denied), EXIT_ACCESS_DENIED);
        assert_eq!(setup_exit_code(&Error::from(ErrorKind::NotFound)), 1);
    }

    #[cfg(windows)]
    #[test]
    fn error_access_denied_is_permission_denied() {
        // ERROR_ACCESS_DENIED
        let denied = Error::from_raw_os_error(5);
        assert_eq!(setup_exit_code(&denied), EXIT_ACCESS_DENIED);
    }
}
