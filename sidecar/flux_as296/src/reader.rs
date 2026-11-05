//! A reader thread for one open modem: it keeps draining the input reports
//! into a channel while the main loop may be blocked in a write.
//!
//! A device holds off the host by NAKing the OUT endpoint while its TX buffer is
//! full (the primary back-pressure; the busy bit is secondary). A write then
//! blocks. Reading on the same thread would stop with it, and the OS's input
//! report buffer could overflow, losing received frames and status reports. So
//! the modem is opened twice: this thread owns the read handle, the main loop
//! the write handle.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::Arc;

use crate::proto::REPORT_LEN;

/// What the reader thread delivers: an 8-byte report, or the error that ended it.
pub type Report = Result<[u8; REPORT_LEN], String>;

/// How long one read waits, so the thread notices `stop` in time.
const READ_SLICE_MS: i32 = 100;

/// Start a reader thread around `read` (`read(buf, timeout_ms)`, `Ok(0)` = nothing
/// yet). It stops after an error, a short report, or once `stop` is set.
pub fn spawn<R>(mut read: R) -> (mpsc::Receiver<Report>, Arc<AtomicBool>)
where
    R: FnMut(&mut [u8; REPORT_LEN], i32) -> Result<usize, String> + Send + 'static,
{
    let (tx, rx) = mpsc::channel();
    let stop = Arc::new(AtomicBool::new(false));
    let flag = stop.clone();
    std::thread::spawn(move || {
        while !flag.load(Ordering::Relaxed) {
            let mut buf = [0u8; REPORT_LEN];
            let msg = match read(&mut buf, READ_SLICE_MS) {
                Ok(0) => continue,
                Ok(n) if n == REPORT_LEN => Ok(buf),
                // as296.dll treats a short report as an error and reopens.
                Ok(n) => Err(format!("short input report ({n} bytes)")),
                Err(e) => Err(format!("read failed: {e}")),
            };
            let last = msg.is_err();
            if tx.send(msg).is_err() || last {
                return;
            }
        }
    });
    (rx, stop)
}

/// `Device::read` on top of the channel.
pub fn recv(
    rx: &mpsc::Receiver<Report>,
    buf: &mut [u8; REPORT_LEN],
    timeout_ms: i32,
) -> Result<usize, String> {
    let wait = std::time::Duration::from_millis(timeout_ms.max(0) as u64);
    let got = if timeout_ms <= 0 {
        rx.try_recv().map_err(|e| match e {
            mpsc::TryRecvError::Empty => None,
            mpsc::TryRecvError::Disconnected => Some(()),
        })
    } else {
        rx.recv_timeout(wait).map_err(|e| match e {
            mpsc::RecvTimeoutError::Timeout => None,
            mpsc::RecvTimeoutError::Disconnected => Some(()),
        })
    };
    match got {
        Ok(Ok(p)) => {
            *buf = p;
            Ok(REPORT_LEN)
        }
        Ok(Err(e)) => Err(e),
        Err(None) => Ok(0),
        Err(Some(())) => Err("the reader thread stopped".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn reports_keep_arriving_while_the_main_thread_is_blocked() {
        let mut n = 0u8;
        let (rx, stop) = spawn(move |buf, _t| {
            if n < 5 {
                n += 1;
                *buf = [n; REPORT_LEN];
                Ok(REPORT_LEN)
            } else {
                std::thread::sleep(Duration::from_millis(5));
                Ok(0)
            }
        });
        // The main thread is "blocked in a write" for a while ...
        std::thread::sleep(Duration::from_millis(100));
        // ... and finds every report waiting.
        let mut got = Vec::new();
        let mut buf = [0u8; REPORT_LEN];
        while recv(&rx, &mut buf, 0).unwrap() == REPORT_LEN {
            got.push(buf[0]);
        }
        assert_eq!(got, vec![1, 2, 3, 4, 5]);
        stop.store(true, Ordering::Relaxed);
    }

    #[test]
    fn an_error_or_short_report_ends_the_reader_and_is_reported() {
        let (rx, _stop) = spawn(|_buf, _t| Ok(3));
        let mut buf = [0u8; REPORT_LEN];
        let t = Instant::now();
        let e = loop {
            match recv(&rx, &mut buf, 50) {
                Ok(0) if t.elapsed() < Duration::from_secs(2) => continue,
                other => break other,
            }
        };
        assert_eq!(e, Err("short input report (3 bytes)".into()));
        // Then the channel is closed: an error, not silence.
        assert!(recv(&rx, &mut buf, 50).is_err());
    }

    #[test]
    fn stop_ends_the_thread() {
        let (rx, stop) = spawn(|_b, t| {
            std::thread::sleep(Duration::from_millis(t as u64));
            Ok(0)
        });
        stop.store(true, Ordering::Relaxed);
        let mut buf = [0u8; REPORT_LEN];
        let t = Instant::now();
        while recv(&rx, &mut buf, 50) == Ok(0) {
            assert!(t.elapsed() < Duration::from_secs(2), "thread did not stop");
        }
    }
}
