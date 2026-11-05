//! Is an original FlexNet/32 kernel running? (Windows only.)
//!
//! `as296.dll` and this sidecar both reach the modem through the Windows HID
//! class driver, and both open it shared (channel-as296.md §4: `FILE_SHARE_READ
//! | FILE_SHARE_WRITE`; hidapi's windows-native backend does the same). So both
//! can open it at once. The HID class driver then gives each handle its own copy
//! of the input reports, and the two programs' output reports and feature
//! reports interleave on the same modem. That this corrupts both streams is
//! _inferred_ from those semantics, not tested.
//!
//! Neither side can see the other's handle. The cheap check here is the
//! FlexNet presence mutex: `FlexNet-Controller` (2000 FLEXCTL) or
//! `Global\FlexNet Kernel` (2002 `flexnet.dll`). FluxNet's own `flux_flexapi`
//! creates the same names (sidecar/flux_flexapi/src/names.rs), so the core
//! tells the sidecar whether it runs one (`Config::own_shim`).

use crate::engine::ConflictProbe;

pub const FLEXNET_MUTEXES: [&str; 2] = ["FlexNet-Controller", "Global\\FlexNet Kernel"];

pub struct SystemProbe;

#[cfg(windows)]
impl ConflictProbe for SystemProbe {
    fn flexnet_mutexes(&self) -> Vec<&'static str> {
        use windows_sys::Win32::Foundation::CloseHandle;
        use windows_sys::Win32::System::Threading::{OpenMutexW, SYNCHRONIZATION_SYNCHRONIZE};
        FLEXNET_MUTEXES
            .iter()
            .copied()
            .filter(|name| {
                let w: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
                // SAFETY: a NUL-terminated wide string; the handle is closed.
                let h = unsafe { OpenMutexW(SYNCHRONIZATION_SYNCHRONIZE, 0, w.as_ptr()) };
                if h.is_null() {
                    false
                } else {
                    unsafe { CloseHandle(h) };
                    true
                }
            })
            .collect()
    }
}

#[cfg(not(windows))]
impl ConflictProbe for SystemProbe {
    fn flexnet_mutexes(&self) -> Vec<&'static str> {
        Vec::new()
    }
}
