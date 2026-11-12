//! Contract test (Windows): start the server and, from this process (a client
//! in the same session), open every named object of the active profile
//! (`names::contract`), for both profiles. With the server in the user's
//! session the NT profile also offers the bare-name event copies Paxon opens.
#![cfg(windows)]

use flux_flexapi::names::{self, Kind};
use std::ffi::CString;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};
use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
use windows_sys::Win32::System::Memory::{OpenFileMappingA, FILE_MAP_READ};
use windows_sys::Win32::System::RemoteDesktop::ProcessIdToSessionId;
use windows_sys::Win32::System::Threading::{GetCurrentProcessId, OpenEventA, OpenMutexW};

// the generic access right (winnt.h)
const SYNCHRONIZE: u32 = 0x0010_0000;

fn open(kind: Kind, name: &str) -> HANDLE {
    let n = CString::new(name).unwrap();
    let p = n.as_ptr() as *const u8;
    unsafe {
        match kind {
            Kind::Mapping => OpenFileMappingA(FILE_MAP_READ, 0, p),
            Kind::Event => OpenEventA(SYNCHRONIZE, 0, p),
            Kind::Mutex => {
                // windows-sys has only the wide form of OpenMutex
                let w: Vec<u16> = name.encode_utf16().chain([0]).collect();
                OpenMutexW(SYNCHRONIZE, 0, w.as_ptr())
            }
        }
    }
}

fn user_session() -> bool {
    let mut sid = 0u32;
    unsafe { ProcessIdToSessionId(GetCurrentProcessId(), &mut sid) != 0 && sid != 0 }
}

fn server(legacy: bool) -> Child {
    let mut c = Command::new(env!("CARGO_BIN_EXE_flux_flexapi"));
    if legacy {
        c.env("FLUX_FLEXAPI_PROFILE", "legacy");
    }
    c.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    c.spawn().expect("start flux_flexapi")
}

fn check(legacy: bool) {
    let mut child = server(legacy);
    let presence = names::presence(legacy);
    let deadline = Instant::now() + Duration::from_secs(15);
    while open(Kind::Mutex, &presence).is_null() {
        assert!(Instant::now() < deadline, "server did not come up");
        std::thread::sleep(Duration::from_millis(100));
    }
    std::thread::sleep(Duration::from_millis(300));
    let mut missing = vec![];
    for (kind, name) in names::contract(legacy, user_session()) {
        let h = open(kind, &name);
        if h.is_null() {
            missing.push(format!("{kind:?} {name}"));
        } else {
            unsafe { CloseHandle(h) };
        }
    }
    let _ = child.kill();
    let _ = child.wait();
    assert!(missing.is_empty(), "cannot open: {missing:?}");
}

#[test]
fn every_named_object_opens_in_both_profiles() {
    check(false);
    // the legacy presence mutex is a different name, so no overlap
    check(true);
}
