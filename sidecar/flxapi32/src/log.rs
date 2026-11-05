//! Optional debug log: one line per API call (export, arguments, result) plus
//! mailbox events. **Off by default.** Enable with either
//!
//! * environment variable `FLUX_FLXAPI_LOG` = a file path, or `1` for
//!   `%TEMP%\flxapi32.log`; or
//! * registry `HKCU\Software\FluxNet\flxapi32`, REG_SZ value `LogFile` = a file path
//!   (handy for apps started from Explorer, where setting an env var is awkward).
//!
//! Lines: `HH:MM:SS.mmm pid=… tid=… <message>`. The file is opened in append mode
//! once per process; write errors are ignored (logging must never break the app).

use std::fs::{File, OpenOptions};
use std::io::Write;
use std::sync::{Mutex, OnceLock};

static SINK: OnceLock<Option<Mutex<File>>> = OnceLock::new();

/// Resolve the log path from an env value / registry value (pure; testable).
pub fn resolve_path(
    env: Option<String>,
    reg: Option<String>,
    temp: Option<String>,
) -> Option<String> {
    let pick = |v: String| -> Option<String> {
        let v = v.trim().to_string();
        match v.as_str() {
            "" | "0" => None,
            "1" => Some(format!(
                "{}\\flxapi32.log",
                temp.clone().unwrap_or_else(|| ".".into())
            )),
            _ => Some(v),
        }
    };
    env.and_then(pick).or_else(|| reg.and_then(pick))
}

fn sink() -> &'static Option<Mutex<File>> {
    SINK.get_or_init(|| {
        let path = resolve_path(
            std::env::var("FLUX_FLXAPI_LOG").ok(),
            registry_log_file(),
            std::env::var("TEMP").ok(),
        )?;
        let f = OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .ok()?;
        Some(Mutex::new(f))
    })
}

/// Is logging on? (Cheap after the first call.) Lets callers skip formatting.
#[allow(dead_code)]
pub fn enabled() -> bool {
    sink().is_some()
}

/// Append one line (no-op when logging is off).
pub fn line(msg: &str) {
    if let Some(m) = sink() {
        if let Ok(mut f) = m.lock() {
            let _ = writeln!(
                f,
                "{} pid={} tid={} {}",
                timestamp(),
                std::process::id(),
                tid(),
                msg
            );
        }
    }
}

/// Render bytes for the log: printable ASCII as-is, others as `\xNN` (bounded).
pub fn bytes(b: &[u8]) -> String {
    let mut s = String::new();
    for &c in b.iter().take(96) {
        if (0x20..0x7f).contains(&c) && c != b'\\' {
            s.push(c as char);
        } else {
            s.push_str(&format!("\\x{c:02x}"));
        }
    }
    if b.len() > 96 {
        s.push_str(&format!("…(+{})", b.len() - 96));
    }
    s
}

#[cfg(windows)]
fn tid() -> u32 {
    unsafe { windows_sys::Win32::System::Threading::GetCurrentThreadId() }
}
#[cfg(not(windows))]
fn tid() -> u32 {
    0
}

#[cfg(windows)]
fn timestamp() -> String {
    let mut t: windows_sys::Win32::Foundation::SYSTEMTIME = unsafe { std::mem::zeroed() };
    unsafe { windows_sys::Win32::System::SystemInformation::GetLocalTime(&mut t) };
    format!(
        "{:02}:{:02}:{:02}.{:03}",
        t.wHour, t.wMinute, t.wSecond, t.wMilliseconds
    )
}
#[cfg(not(windows))]
fn timestamp() -> String {
    let d = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default();
    format!("{}.{:03}", d.as_secs(), d.subsec_millis())
}

#[cfg(windows)]
fn registry_log_file() -> Option<String> {
    use windows_sys::Win32::System::Registry::{RegGetValueA, HKEY_CURRENT_USER, RRF_RT_REG_SZ};
    let key = b"Software\\FluxNet\\flxapi32\0";
    let val = b"LogFile\0";
    let mut buf = [0u8; 520];
    let mut len = buf.len() as u32;
    let rc = unsafe {
        RegGetValueA(
            HKEY_CURRENT_USER,
            key.as_ptr(),
            val.as_ptr(),
            RRF_RT_REG_SZ,
            std::ptr::null_mut(),
            buf.as_mut_ptr() as *mut _,
            &mut len,
        )
    };
    if rc != 0 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    Some(String::from_utf8_lossy(&buf[..end]).into_owned())
}
#[cfg(not(windows))]
fn registry_log_file() -> Option<String> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn path_resolution() {
        assert_eq!(resolve_path(None, None, None), None);
        assert_eq!(resolve_path(Some("0".into()), None, None), None);
        assert_eq!(
            resolve_path(Some("1".into()), None, Some("C:\\T".into())),
            Some("C:\\T\\flxapi32.log".into())
        );
        assert_eq!(
            resolve_path(None, Some("D:\\x.log".into()), None),
            Some("D:\\x.log".into())
        );
        assert_eq!(
            resolve_path(Some("E:\\e.log".into()), Some("D:\\x.log".into()), None),
            Some("E:\\e.log".into()),
            "env wins"
        );
    }

    #[test]
    fn byte_rendering() {
        assert_eq!(bytes(b"AB\x00\\"), "AB\\x00\\x5c");
    }
}
