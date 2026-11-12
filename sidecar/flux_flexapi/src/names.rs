//! The server's Win32 object names per profile (README "Object names and
//! sessions"). Pure, so the contract is unit-tested on every host; `main.rs`
//! creates the objects under these names.
//!
//! * **legacy**: the bare names of the 2000 build (`Flxapi32.dll` 2000 and
//!   its FLEXCTL), for a station in the user's session.
//! * **NT**: the `Global\` names of the 2002 build (`Flxapi32.dll` 2002 and
//!   `flexnet.dll`), with the exceptions the 2002 kernel and client make.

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

/// The route section: `flexnet_routes` (2000 client) or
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

/// A kernel notification event's name: the profile prefix (the 2002 kernel
/// creates `Global\FlexNet Node Frame` too, measured).
pub fn kernel_event(legacy: bool, name: &str) -> String {
    format!("{}{name}", prefix(legacy))
}

/// The `FlexNet Device State` event (`l1_sp` signals it).
pub const DEVICE_STATE: &str = "FlexNet Device State";

/// The `FlexNet Trace Data` event (pulsed per monitored frame).
pub const TRACE_DATA: &str = "FlexNet Trace Data";

/// The events that also get a **bare-name copy**: Paxon opens the kernel
/// events without `Global\` (and polls every 200 ms if the open fails). In
/// the NT profile, when the server runs in the user's session, it creates
/// these under their bare names too and pulses both copies. The legacy
/// profile is bare throughout.
pub fn bare_copies(legacy: bool, user_session: bool) -> Vec<&'static str> {
    if legacy || !user_session {
        return vec![];
    }
    events::ALL.iter().copied().chain([TRACE_DATA]).collect()
}

/// What kind of named object a client opens.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Mapping,
    Event,
    Mutex,
}

/// Every named object a client of the active profile opens (the contract the
/// server must meet; `FlexNet Route Change` is a registered window message,
/// not an object).
pub fn contract(legacy: bool, user_session: bool) -> Vec<(Kind, String)> {
    let p = prefix(legacy);
    let mut v = vec![
        (Kind::Mapping, format!("{p}FlexNet API RAM")),
        (Kind::Event, format!("{p}FlexNet API Request")),
        (Kind::Event, format!("{p}FlexNet API Reply")),
        (Kind::Mapping, route_section(legacy)),
        (Kind::Mutex, format!("{p}FlexNet AX.25 Routes")),
        (Kind::Mapping, format!("{p}FlexNet IP Routes")),
        (Kind::Mutex, format!("{p}FlexNet IP Routes Update Mutex")),
        (Kind::Event, format!("{p}FlexNet Parmwindow")),
        (Kind::Event, format!("{p}{TRACE_DATA}")),
        (Kind::Event, format!("{p}{DEVICE_STATE}")),
        (Kind::Mutex, presence(legacy)),
    ];
    v.extend(api_locks(legacy).into_iter().map(|n| (Kind::Mutex, n)));
    v.extend(
        events::ALL
            .iter()
            .map(|n| (Kind::Event, kernel_event(legacy, n))),
    );
    v.extend(
        bare_copies(legacy, user_session)
            .into_iter()
            .map(|n| (Kind::Event, n.to_string())),
    );
    v
}

/// The window class the 2002 client's `ax_init` looks for
/// (`FindWindowA("FlexNet Control", NULL)`).
pub const CONTROL_WINDOW_CLASS: &str = "FlexNet Control";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bare_copies_only_for_nt_in_the_user_session() {
        assert!(bare_copies(true, true).is_empty());
        assert!(bare_copies(false, false).is_empty());
        let b = bare_copies(false, true);
        assert_eq!(b.len(), 7);
        assert!(b.contains(&"FlexNet QSO Data") && b.contains(&"FlexNet Trace Data"));
        assert!(b.contains(&"FlexNet Node Frame"));
    }

    #[test]
    fn the_contract_lists_every_object_once() {
        let nt = contract(false, true);
        let names: Vec<&str> = nt.iter().map(|(_, n)| n.as_str()).collect();
        for n in [
            "Global\\FlexNet API RAM",
            "Global\\FlexNet Kernel",
            "Global\\FlexNet API Lock",
            "Global\\FlexNet QSO Data",
            "FlexNet QSO Data",
            "Global\\FlexNet Node Frame",
            "Global\\FlexNet Device State",
            "Global\\FlexNet Trace Data",
            "FlexNet Trace Data",
            "Global\\FlexNet Parmwindow",
        ] {
            assert!(names.contains(&n), "{n}");
        }
        let mut sorted = names.clone();
        sorted.sort();
        sorted.dedup();
        assert_eq!(sorted.len(), names.len(), "no duplicates");
        let legacy = contract(true, true);
        assert!(legacy.iter().all(|(_, n)| !n.starts_with("Global")));
        assert!(legacy
            .iter()
            .any(|(k, n)| *k == Kind::Mutex && n == "FlexNet-Controller"));
    }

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
            "Global\\FlexNet Node Frame",
            "Global\\ in the 2002 kernel too (measured)"
        );
    }
}
