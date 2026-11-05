//! The real modem through the `hidapi` crate (backends: see Cargo.toml).

use std::ffi::CString;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};

use hidapi::{HidApi, HidDevice};

use crate::engine::{Device, Opener};
use crate::msg::Select;
use crate::proto::{OutReport, REPORT_LEN};
use crate::reader;

/// One open modem: the write handle here, the read handle in a reader thread
/// (`reader.rs`), so a write held off by the device's NAK does not stop the
/// input reports from being drained.
pub struct HidModem {
    writer: HidDevice,
    rx: mpsc::Receiver<reader::Report>,
    stop: Arc<AtomicBool>,
}

impl Drop for HidModem {
    fn drop(&mut self) {
        // The reader thread closes its handle within one read slice.
        self.stop.store(true, Ordering::Relaxed);
    }
}

impl Device for HidModem {
    fn write(&mut self, report: &OutReport) -> Result<(), String> {
        // The return value is not a byte count on every backend (windows-native
        // returns 0 for a write that completed at once), so only errors count.
        // A device NAKing its OUT endpoint makes this block; on Windows the
        // windows-native backend gives up after 1 s and reports an error, which
        // reopens the modem. Whether the original firmware ever NAKs that long
        // is _TODO: verify_ on hardware.
        self.writer
            .write(report)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    fn send_feature(&mut self, report: &OutReport) -> Result<(), String> {
        self.writer
            .send_feature_report(report)
            .map_err(|e| e.to_string())
    }

    fn read(&mut self, buf: &mut [u8; REPORT_LEN], timeout_ms: i32) -> Result<usize, String> {
        reader::recv(&self.rx, buf, timeout_ms)
    }
}

#[derive(Default)]
pub struct HidOpener {
    api: Option<HidApi>,
}

impl Opener for HidOpener {
    type Dev = HidModem;

    fn open(&mut self, vid: u16, pid: u16, select: &Select) -> Result<(HidModem, String), String> {
        let api = match self.api.as_mut() {
            Some(a) => {
                a.refresh_devices()
                    .map_err(|e| format!("HID enumeration: {e}"))?;
                a
            }
            None => {
                let api = HidApi::new().map_err(|e| format!("HID init: {e}"))?;
                // The modem is opened twice (read and write handles), which the
                // macOS backend's default exclusive open would refuse.
                #[cfg(target_os = "macos")]
                api.set_open_exclusive(false);
                self.api.insert(api)
            }
        };
        let wanted = |d: &&hidapi::DeviceInfo| {
            d.vendor_id() == vid
                && d.product_id() == pid
                && match select {
                    Select::First => true,
                    Select::Serial(s) => d.serial_number() == Some(s.as_str()),
                    Select::Path(p) => d.path().to_str().is_ok_and(|x| x == p),
                }
        };
        let Some(info) = api.device_list().find(wanted) else {
            return Err(match select {
                Select::First => format!("no HID device {vid:04x}:{pid:04x} found"),
                Select::Serial(s) => format!("no HID device {vid:04x}:{pid:04x} with serial {s:?}"),
                Select::Path(p) => format!("no HID device {vid:04x}:{pid:04x} at {p:?}"),
            });
        };
        let desc = format!(
            "{vid:04x}:{pid:04x} at {} (product {:?}, serial {:?})",
            info.path().to_string_lossy(),
            info.product_string().unwrap_or(""),
            info.serial_number().unwrap_or(""),
        );
        let path: CString = info.path().to_owned();
        let writer = api
            .open_path(&path)
            .map_err(|e| format!("open {desc}: {e}"))?;
        let read_handle = api
            .open_path(&path)
            .map_err(|e| format!("open {desc} (read handle): {e}"))?;
        // Without report IDs, every backend returns the payload without the
        // ID byte (windows-native strips Windows' leading 0x00).
        let (rx, stop) = reader::spawn(move |buf, t| {
            read_handle
                .read_timeout(&mut buf[..], t)
                .map_err(|e| e.to_string())
        });
        Ok((HidModem { writer, rx, stop }, desc))
    }
}
