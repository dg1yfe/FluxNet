//! The server's Win32 object names per profile (README "Object names and
//! sessions"). Pure, so the contract is unit-tested on every host; `main.rs`
//! creates the objects under these names.
//!
//! * **legacy**: the bare names of the 2000 build (`Flxapi32.dll` 2000 and
//!   its FLEXCTL), for a station in the user's session.
//! * **NT**: the `Global\` names of the 2002 build (`Flxapi32.dll` 2002 and
//!   `flexnet.dll`), with the exceptions the 2002 kernel and client make
//!   (analysis repo `api-conformance.md` §4).

use crate::bridge::events;

/// The prefix for most objects: none (legacy) or `Global\` (NT).
pub fn prefix(legacy: bool) -> &'static str {
    if legacy {
        ""
    } else {
        "Global\\"
    }
}

/// The owned presence mutex: `FlexNet-Controller` (2000 clients) or
/// `Global\FlexNet Kernel` (the 2002 kernel's singleton).
pub fn presence(legacy: bool) -> String {
    if legacy {
        "FlexNet-Controller".into()
    } else {
        "Global\\FlexNet Kernel".into()
    }
}

/// The route section: `flexnet_routes` (2000 client, `0x10001175`) or
/// `Global\FlexNet AX25 routes` (2002 client `DllMain`, which fails to load if
/// it cannot create or open it).
pub fn route_section(legacy: bool) -> String {
    if legacy {
        "flexnet_routes".into()
    } else {
        "Global\\FlexNet AX25 routes".into()
    }
}

/// The mailbox lock mutexes the server creates (clients create-or-open them):
/// `FlexNet API Mutex` (2000 client) or `Global\FlexNet API Lock` (2002
/// client). The NT profile also creates `Global\FlexNet API Mutex`, the NT
/// name of the earlier contract, for clients that still use it.
pub fn api_locks(legacy: bool) -> Vec<String> {
    if legacy {
        vec!["FlexNet API Mutex".into()]
    } else {
        vec![
            "Global\\FlexNet API Lock".into(),
            "Global\\FlexNet API Mutex".into(),
        ]
    }
}

/// A kernel notification event's name. `FlexNet Node Frame` stays bare in the
/// 2002 kernel too; the others get the profile prefix.
pub fn kernel_event(legacy: bool, name: &str) -> String {
    if name == events::NODE_FRAME {
        name.into()
    } else {
        format!("{}{name}", prefix(legacy))
    }
}

/// The window class the 2002 client's `ax_init` looks for
/// (`FindWindowA("FlexNet Control", NULL)`, Flxapi32.dll `FUN_10002840`).
pub const CONTROL_WINDOW_CLASS: &str = "FlexNet Control";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_names_are_the_2000_builds() {
        assert_eq!(presence(true), "FlexNet-Controller");
        assert_eq!(route_section(true), "flexnet_routes");
        assert_eq!(api_locks(true), ["FlexNet API Mutex"]);
        assert_eq!(kernel_event(true, events::QSO_DATA), "FlexNet QSO Data");
    }

    #[test]
    fn nt_names_are_the_2002_builds() {
        assert_eq!(presence(false), "Global\\FlexNet Kernel");
        assert_eq!(route_section(false), "Global\\FlexNet AX25 routes");
        assert_eq!(api_locks(false)[0], "Global\\FlexNet API Lock");
        assert_eq!(
            kernel_event(false, events::CONNECT_REQUEST),
            "Global\\FlexNet Connect Request"
        );
        assert_eq!(
            kernel_event(false, events::NODE_FRAME),
            "FlexNet Node Frame",
            "bare in the 2002 kernel too"
        );
    }
}
