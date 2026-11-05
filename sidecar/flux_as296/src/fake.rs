//! A software stand-in for the modem, for testing the core end to end without
//! hardware (`FLUX_AS296_FAKE=loopback`, README "Testing"). It is **not** a
//! model of the firmware: it accepts the feature report, sends one status
//! report (version `0xFE`, status 0), and returns every output report as an
//! input report, so a transmitted frame comes back as a received one.

use std::collections::VecDeque;

use crate::engine::{Device, Opener};
use crate::msg::Select;
use crate::proto::{OutReport, FEND, REPORT_LEN};

pub struct Loopback {
    queue: VecDeque<[u8; REPORT_LEN]>,
}

impl Device for Loopback {
    fn write(&mut self, r: &OutReport) -> Result<(), String> {
        let mut p = [0u8; REPORT_LEN];
        p.copy_from_slice(&r[1..]);
        self.queue.push_back(p);
        Ok(())
    }

    fn send_feature(&mut self, _r: &OutReport) -> Result<(), String> {
        Ok(())
    }

    fn read(&mut self, buf: &mut [u8; REPORT_LEN], timeout_ms: i32) -> Result<usize, String> {
        match self.queue.pop_front() {
            Some(p) => {
                *buf = p;
                Ok(REPORT_LEN)
            }
            None => {
                if timeout_ms > 0 {
                    std::thread::sleep(std::time::Duration::from_millis(timeout_ms as u64));
                }
                Ok(0)
            }
        }
    }
}

pub struct LoopbackOpener;

impl Opener for LoopbackOpener {
    type Dev = Loopback;
    fn open(&mut self, vid: u16, pid: u16, _s: &Select) -> Result<(Loopback, String), String> {
        let mut queue = VecDeque::new();
        queue.push_back([FEND, 0x21, 0, 0xFE, 0, 0, 0, FEND]);
        Ok((
            Loopback { queue },
            format!("{vid:04x}:{pid:04x} loopback fake"),
        ))
    }
}
