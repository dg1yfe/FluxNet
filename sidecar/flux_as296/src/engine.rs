//! The sidecar's state machine, independent of the real HID API so it can be
//! tested with a mock device (`tests` below): open + configure, TX (TX-delay
//! command, chunking), RX (status demux), and re-find/reopen after an error or
//! an unplug.

use std::time::{Duration, Instant};

use crate::msg::{Config, DeviceState, In, Level, Out, Select, TxResult};
use crate::proto::{self, Inbound, OutReport, REPORT_LEN};

/// One open modem.
pub trait Device {
    /// Write one output report (ID 0 + 8 bytes).
    fn write(&mut self, report: &OutReport) -> Result<(), String>;
    /// Send the feature report (ID 0 + 8 bytes).
    fn send_feature(&mut self, report: &OutReport) -> Result<(), String>;
    /// Read one input report's payload. `Ok(0)` = nothing within `timeout_ms`.
    fn read(&mut self, buf: &mut [u8; REPORT_LEN], timeout_ms: i32) -> Result<usize, String>;
}

/// Finds and opens a modem.
pub trait Opener {
    type Dev: Device;
    /// Open the first device matching `vid`/`pid`/`select`; `Ok((dev, info))`,
    /// where `info` describes it for the log.
    fn open(&mut self, vid: u16, pid: u16, select: &Select) -> Result<(Self::Dev, String), String>;
}

/// Is an original FlexNet kernel running? (`conflict.rs`; always false off
/// Windows.)
pub trait ConflictProbe {
    /// The names of the FlexNet presence mutexes that exist.
    fn flexnet_mutexes(&self) -> Vec<&'static str>;
}

/// How long to wait before the next open attempt after a failure or a loss.
/// `as296.dll` re-finds on the next RX/TX after a 10 ms sleep; FluxNet waits
/// longer so an absent modem does not turn into an enumeration loop. A policy
/// choice, not a hardware fact.
pub const REOPEN_DELAY: Duration = Duration::from_millis(500);

/// How long a set "not ready" bit holds TX back. The device's NAK on the OUT
/// endpoint is the primary back-pressure (FlexNet's own driver ignores the
/// bit), so a bit that stays set longer is not trusted: after this the frame is
/// written anyway and the write blocks if the device really cannot take it.
/// _TODO: verify_ the value against real firmware.
pub const BUSY_HOLD: Duration = Duration::from_secs(10);

/// Most input reports drained per `poll` before the collected RX bytes go out.
const RX_BATCH: usize = 64;

pub struct Engine<O: Opener, P: ConflictProbe> {
    opener: O,
    probe: P,
    cfg: Option<Config>,
    dev: Option<O::Dev>,
    next_open: Option<Instant>,
    /// The TX delay the modem has now for the current TX rate (the feature
    /// report's value after an open; then each TXDELAY command's).
    txd_sent: Option<u8>,
    /// The last DEVICE state/info reported, to report changes only.
    last_device: Option<(DeviceState, String)>,
    warned_conflict: bool,
    /// The last status byte from the modem (0 while closed).
    status: u8,
    /// Since when the "not ready" bit has been set ([`BUSY_HOLD`]).
    busy_since: Option<Instant>,
    /// The firmware version byte of the first status report since the open.
    version: Option<u8>,
}

impl<O: Opener, P: ConflictProbe> Engine<O, P> {
    pub fn new(opener: O, probe: P) -> Self {
        Engine {
            opener,
            probe,
            cfg: None,
            dev: None,
            next_open: None,
            txd_sent: None,
            last_device: None,
            warned_conflict: false,
            status: 0,
            busy_since: None,
            version: None,
        }
    }

    pub fn is_open(&self) -> bool {
        self.dev.is_some()
    }

    /// Handle one message from the core. Returns what to send back.
    pub fn on_msg(&mut self, m: In, now: Instant) -> Vec<Out> {
        let mut out = Vec::new();
        match m {
            In::Config(c) => {
                if self.dev.take().is_some() {
                    self.report(&mut out, DeviceState::Down, "reconfigured".into());
                }
                self.cfg = Some(c);
                self.warned_conflict = false;
                self.next_open = Some(now);
                self.try_open(now, &mut out);
            }
            In::SetTxd(t) => {
                if let Some(c) = self.cfg.as_mut() {
                    c.txd = t;
                }
            }
            In::Tx(bytes) => self.tx(&bytes, now, &mut out),
        }
        out
    }

    /// Open if due; then drain the input reports that arrive within
    /// `timeout_ms` (the first read waits that long, the rest do not).
    pub fn poll(&mut self, now: Instant, timeout_ms: i32) -> Vec<Out> {
        let mut out = Vec::new();
        if self.dev.is_none() {
            self.try_open(now, &mut out);
        }
        self.read_reports(now, timeout_ms, &mut out);
        out
    }

    fn report(&mut self, out: &mut Vec<Out>, s: DeviceState, info: String) {
        let next = Some((s, info.clone()));
        if self.last_device != next {
            self.last_device = next;
            out.push(Out::Device(s, info));
        }
    }

    fn lose(&mut self, now: Instant, why: String, out: &mut Vec<Out>) {
        self.dev = None;
        self.txd_sent = None;
        self.status = 0;
        self.busy_since = None;
        self.version = None;
        self.next_open = Some(now + REOPEN_DELAY);
        self.report(out, DeviceState::Down, why);
    }

    fn try_open(&mut self, now: Instant, out: &mut Vec<Out>) {
        let Some(cfg) = self.cfg.clone() else { return };
        if self.next_open.is_some_and(|t| now < t) {
            return;
        }
        // Coexistence with the original FlexNet/32 (README "Windows"): two
        // programs on one AS296 interleave their reports and override each
        // other's configuration. FlexNet's presence mutex is also created by
        // FluxNet's own flux_flexapi, so it only means "original kernel"
        // when this station runs no shim.
        let found = self.probe.flexnet_mutexes();
        if !found.is_empty() && !cfg.own_shim {
            let what = format!(
                "an original FlexNet kernel seems to be running ({} exists). If it drives this \
                 AS296 (as296.dll), both programs will corrupt each other's traffic; stop FlexNet.",
                found.join(", ")
            );
            if cfg.refuse_on_flexnet {
                self.next_open = Some(now + REOPEN_DELAY * 10);
                self.report(out, DeviceState::Refused, what);
                return;
            }
            if !self.warned_conflict {
                self.warned_conflict = true;
                out.push(Out::Log(Level::Warning, what));
            }
        }
        match self.opener.open(cfg.vid, cfg.pid, &cfg.select) {
            Ok((mut dev, info)) => {
                let rep = proto::config_report(cfg.mode, cfg.txd);
                match dev.send_feature(&rep) {
                    Ok(()) => {
                        self.txd_sent = cfg.mode.tx_rate().map(|r| cfg.txd.for_rate(r));
                        self.dev = Some(dev);
                        self.next_open = None;
                        self.report(out, DeviceState::Up, info);
                    }
                    Err(e) => self.lose(now, format!("{info}: config report failed: {e}"), out),
                }
            }
            Err(e) => self.lose(now, e, out),
        }
    }

    fn tx(&mut self, kiss: &[u8], now: Instant, out: &mut Vec<Out>) {
        let Some(cfg) = self.cfg.clone() else {
            out.push(Out::TxDone(TxResult::NoDevice));
            return;
        };
        let Some(rate) = cfg.mode.tx_rate() else {
            out.push(Out::TxDone(TxResult::ReceiveOnly));
            return;
        };
        let Some(dev) = self.dev.as_mut() else {
            out.push(Out::TxDone(TxResult::NoDevice));
            return;
        };
        // "Modem not ready" (firmware 1.0g+, Linux driver): send nothing; the
        // core holds the frame until a status report clears the bit, at most
        // BUSY_HOLD, then it goes out anyway (the device's NAK paces it).
        if self.status & proto::STATUS_BUSY != 0 {
            if self
                .busy_since
                .is_some_and(|t| now.duration_since(t) < BUSY_HOLD)
            {
                out.push(Out::TxDone(TxResult::Busy));
                return;
            }
            out.push(Out::Log(
                Level::Warning,
                format!(
                    "the modem's not-ready bit has been set for over {BUSY_HOLD:?}; sending anyway"
                ),
            ));
        }
        let txd = cfg.txd.for_rate(rate);
        let mut reports = Vec::new();
        if self.txd_sent != Some(txd) {
            reports.push(proto::txdelay_report(txd));
        }
        reports.extend(proto::chunk(kiss));
        for r in &reports {
            if let Err(e) = dev.write(r) {
                out.push(Out::TxDone(TxResult::Error));
                self.lose(now, format!("write failed: {e}"), out);
                return;
            }
        }
        self.txd_sent = Some(txd);
        out.push(Out::TxDone(TxResult::Ok));
    }

    fn read_reports(&mut self, now: Instant, timeout_ms: i32, out: &mut Vec<Out>) {
        let mut rx = Vec::new();
        let mut wait = timeout_ms;
        for _ in 0..RX_BATCH {
            let Some(dev) = self.dev.as_mut() else { break };
            let mut buf = [0u8; REPORT_LEN];
            match dev.read(&mut buf, wait) {
                Ok(0) => break,
                Ok(n) if n == REPORT_LEN => match proto::classify(&buf) {
                    Inbound::Status {
                        version,
                        status,
                        raw,
                    } => {
                        if !rx.is_empty() {
                            out.push(Out::Rx(std::mem::take(&mut rx)));
                        }
                        if status & proto::STATUS_BUSY == 0 {
                            self.busy_since = None;
                        } else if self.busy_since.is_none() {
                            self.busy_since = Some(now);
                        }
                        self.status = status;
                        // A different firmware version byte while the handles
                        // stayed open means the modem restarted (or was swapped)
                        // without re-enumerating: send it the configuration again.
                        // A suspend/resume keeps mode and TX delays on the device,
                        // so nothing is resent for that, as the original hosts do.
                        if self.version.is_some_and(|v| v != version) {
                            if let Some(cfg) = self.cfg.as_ref() {
                                let rep = proto::config_report(cfg.mode, cfg.txd);
                                if let Err(e) = dev.send_feature(&rep) {
                                    self.lose(now, format!("config report failed: {e}"), out);
                                    break;
                                }
                                self.txd_sent = cfg.mode.tx_rate().map(|r| cfg.txd.for_rate(r));
                                out.push(Out::Log(
                                    Level::Info,
                                    format!("modem firmware version changed to {version}; configuration resent"),
                                ));
                            }
                        }
                        self.version = Some(version);
                        out.push(Out::Status {
                            version,
                            status,
                            raw,
                        });
                    }
                    Inbound::Data(d) => rx.extend_from_slice(&d),
                },
                // as296.dll treats a short report as an error and reopens.
                Ok(n) => {
                    self.lose(now, format!("short input report ({n} bytes)"), out);
                    break;
                }
                Err(e) => {
                    self.lose(now, format!("read failed: {e}"), out);
                    break;
                }
            }
            wait = 0;
        }
        if !rx.is_empty() {
            // Keep the order: RX bytes before the DEVICE Down a failure added.
            let at = out
                .iter()
                .position(|m| matches!(m, Out::Device(DeviceState::Down, _)))
                .unwrap_or(out.len());
            out.insert(at, Out::Rx(rx));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proto::{Mode, TxDelays, PID_AS296, VID};
    use std::cell::RefCell;
    use std::collections::VecDeque;
    use std::rc::Rc;

    /// What the mock modem saw and what it will return.
    #[derive(Default)]
    struct Wire {
        written: Vec<OutReport>,
        features: Vec<OutReport>,
        input: VecDeque<Result<Vec<u8>, String>>,
        fail_writes: bool,
        plugged: bool,
        opens: usize,
    }

    struct MockDev(Rc<RefCell<Wire>>);
    impl Device for MockDev {
        fn write(&mut self, r: &OutReport) -> Result<(), String> {
            let mut w = self.0.borrow_mut();
            if w.fail_writes || !w.plugged {
                return Err("gone".into());
            }
            w.written.push(*r);
            Ok(())
        }
        fn send_feature(&mut self, r: &OutReport) -> Result<(), String> {
            self.0.borrow_mut().features.push(*r);
            Ok(())
        }
        fn read(&mut self, buf: &mut [u8; 8], _t: i32) -> Result<usize, String> {
            let mut w = self.0.borrow_mut();
            if !w.plugged {
                return Err("device unplugged".into());
            }
            match w.input.pop_front() {
                None => Ok(0),
                Some(Ok(b)) => {
                    buf[..b.len()].copy_from_slice(&b);
                    Ok(b.len())
                }
                Some(Err(e)) => Err(e),
            }
        }
    }

    struct MockOpener(Rc<RefCell<Wire>>);
    impl Opener for MockOpener {
        type Dev = MockDev;
        fn open(&mut self, vid: u16, pid: u16, _s: &Select) -> Result<(MockDev, String), String> {
            let mut w = self.0.borrow_mut();
            if !w.plugged || (vid, pid) != (VID, PID_AS296) {
                return Err("no AS296 found".into());
            }
            w.opens += 1;
            Ok((MockDev(self.0.clone()), "mock".into()))
        }
    }

    struct Probe(Vec<&'static str>);
    impl ConflictProbe for Probe {
        fn flexnet_mutexes(&self) -> Vec<&'static str> {
            self.0.clone()
        }
    }

    fn cfg(mode: Mode) -> Config {
        Config {
            mode,
            txd: TxDelays::default(),
            vid: VID,
            pid: PID_AS296,
            select: Select::First,
            own_shim: false,
            refuse_on_flexnet: false,
        }
    }

    fn rig(plugged: bool) -> (Engine<MockOpener, Probe>, Rc<RefCell<Wire>>) {
        let w = Rc::new(RefCell::new(Wire {
            plugged,
            ..Default::default()
        }));
        (Engine::new(MockOpener(w.clone()), Probe(vec![])), w)
    }

    fn up(o: &[Out]) -> bool {
        o.iter()
            .any(|m| matches!(m, Out::Device(DeviceState::Up, _)))
    }
    fn down(o: &[Out]) -> bool {
        o.iter()
            .any(|m| matches!(m, Out::Device(DeviceState::Down, _)))
    }

    #[test]
    fn open_sends_the_config_report() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        let o = e.on_msg(In::Config(cfg(Mode::M4848)), t);
        assert!(up(&o));
        assert_eq!(
            w.borrow().features,
            vec![[0, 0x14, 12, 25, 2, 2, 16, 2, 0xC0]]
        );
    }

    #[test]
    fn tx_chunks_and_sends_txdelay_only_on_change() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M9696)), t);
        let frame: Vec<u8> = vec![0xC0, 0x20, 1, 2, 3, 4, 5, 6, 7, 8, 0xC0];
        let o = e.on_msg(In::Tx(frame.clone()), t);
        assert_eq!(o, vec![Out::TxDone(TxResult::Ok)]);
        // TxD9600 (12) already went with the feature report: no TXDELAY command.
        assert_eq!(w.borrow().written, proto::chunk(&frame));
        // A new TX delay: one TXDELAY report before the next frame, then none.
        e.on_msg(
            In::SetTxd(TxDelays {
                t9600: 30,
                ..TxDelays::default()
            }),
            t,
        );
        w.borrow_mut().written.clear();
        e.on_msg(In::Tx(frame.clone()), t);
        let mut want = vec![proto::txdelay_report(30)];
        want.extend(proto::chunk(&frame));
        assert_eq!(w.borrow().written, want);
        w.borrow_mut().written.clear();
        e.on_msg(In::Tx(frame.clone()), t);
        assert_eq!(w.borrow().written, proto::chunk(&frame));
    }

    #[test]
    fn pocsag_is_receive_only_and_without_a_device_nothing_is_sent() {
        let (mut e, _w) = rig(true);
        let t = Instant::now();
        assert_eq!(
            e.on_msg(In::Tx(vec![0xC0]), t),
            vec![Out::TxDone(TxResult::NoDevice)]
        );
        e.on_msg(In::Config(cfg(Mode::Pocs)), t);
        assert_eq!(
            e.on_msg(In::Tx(vec![0xC0]), t),
            vec![Out::TxDone(TxResult::ReceiveOnly)]
        );
    }

    #[test]
    fn rx_demuxes_status_reports_from_the_stream() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M9696)), t);
        let st = vec![0xC0, 0x21, 0, 5, 0x04, 0, 0, 0xC0];
        let d1 = vec![0xC0, 0x20, 1, 2, 3, 4, 5, 6];
        let d2 = vec![7, 8, 0xC0, 0xC0, 0xC0, 0xC0, 0xC0, 0xC0];
        for r in [d1.clone(), st.clone(), d2.clone()] {
            w.borrow_mut().input.push_back(Ok(r));
        }
        let o = e.poll(t, 10);
        assert_eq!(
            o,
            vec![
                Out::Rx(d1),
                Out::Status {
                    version: 5,
                    status: 0x04,
                    raw: st.try_into().unwrap()
                },
                Out::Rx(d2),
            ]
        );
    }

    #[test]
    fn busy_status_holds_tx() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M9696)), t);
        w.borrow_mut()
            .input
            .push_back(Ok(vec![0xC0, 0x21, 0, 9, 0x02, 0, 0, 0xC0]));
        e.poll(t, 0);
        assert_eq!(
            e.on_msg(In::Tx(vec![0xC0, 0x20, 0xC0]), t),
            vec![Out::TxDone(TxResult::Busy)]
        );
        assert!(w.borrow().written.is_empty());
        w.borrow_mut()
            .input
            .push_back(Ok(vec![0xC0, 0x21, 0, 9, 0x00, 0, 0, 0xC0]));
        e.poll(t, 0);
        assert_eq!(
            e.on_msg(In::Tx(vec![0xC0, 0x20, 0xC0]), t),
            vec![Out::TxDone(TxResult::Ok)]
        );
    }

    #[test]
    fn a_stuck_busy_bit_holds_tx_only_for_busy_hold() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M9696)), t);
        w.borrow_mut()
            .input
            .push_back(Ok(vec![0xC0, 0x21, 0, 9, 0x02, 0, 0, 0xC0]));
        e.poll(t, 0);
        let frame = vec![0xC0, 0x20, 0xC0];
        let later = t + BUSY_HOLD - Duration::from_millis(1);
        assert_eq!(
            e.on_msg(In::Tx(frame.clone()), later),
            vec![Out::TxDone(TxResult::Busy)]
        );
        // Past the hold: written anyway, with a warning.
        let o = e.on_msg(In::Tx(frame.clone()), t + BUSY_HOLD);
        assert!(matches!(o[0], Out::Log(Level::Warning, _)));
        assert_eq!(o.last(), Some(&Out::TxDone(TxResult::Ok)));
        assert_eq!(w.borrow().written, proto::chunk(&frame));
    }

    #[test]
    fn a_new_firmware_version_mid_session_gets_the_config_again() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M1212)), t);
        let st = |v: u8| Ok(vec![0xC0, 0x21, 0, v, 0, 0, 0, 0xC0]);
        // The same version again (heartbeats): nothing resent.
        for _ in 0..3 {
            w.borrow_mut().input.push_back(st(8));
        }
        e.poll(t, 0);
        assert_eq!(w.borrow().features.len(), 1);
        // A different version: the modem restarted without re-enumerating.
        w.borrow_mut().input.push_back(st(9));
        let o = e.poll(t, 0);
        assert_eq!(w.borrow().features.len(), 2);
        assert_eq!(w.borrow().features[1], w.borrow().features[0]);
        assert!(o.iter().any(|m| matches!(m, Out::Log(Level::Info, _))));
    }

    #[test]
    fn status_is_recognised_only_as_a_whole_aligned_report() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M9696)), t);
        // "C0 21 .. C0" straddling two reports, and starting mid-report: data.
        let r1 = vec![0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0xC0, 0x21];
        let r2 = vec![0, 5, 0x04, 0, 0, 0xC0, 0xC0, 0xC0];
        let r3 = vec![0x41, 0xC0, 0x21, 0, 5, 0x04, 0, 0xC0];
        for r in [r1.clone(), r2.clone(), r3.clone()] {
            w.borrow_mut().input.push_back(Ok(r));
        }
        let o = e.poll(t, 0);
        assert_eq!(o, vec![Out::Rx([r1, r2, r3].concat())]);
        assert_eq!(e.status, 0, "no status taken from the stream");
    }

    #[test]
    fn unplug_and_replug_reopen_and_reconfigure() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M1212)), t);
        assert_eq!(w.borrow().opens, 1);
        // Unplug: the read fails, the device is closed and reported down.
        w.borrow_mut().plugged = false;
        let o = e.poll(t, 10);
        assert!(down(&o) && !e.is_open());
        // While unplugged, a retry reports why once ("not found" now), then
        // the same failure stays quiet.
        let o = e.poll(t + REOPEN_DELAY, 10);
        assert_eq!(
            o,
            vec![Out::Device(DeviceState::Down, "no AS296 found".into())]
        );
        let o = e.poll(t + REOPEN_DELAY * 2, 10);
        assert!(o.is_empty(), "{o:?}");
        // Replug: the next due attempt reopens and sends the config again.
        w.borrow_mut().plugged = true;
        let o = e.poll(t + REOPEN_DELAY * 3, 10);
        assert!(up(&o) && e.is_open());
        assert_eq!(w.borrow().opens, 2);
        assert_eq!(w.borrow().features.len(), 2);
    }

    #[test]
    fn reopen_waits_for_the_delay() {
        let (mut e, w) = rig(false);
        let t = Instant::now();
        let o = e.on_msg(In::Config(cfg(Mode::M9696)), t);
        assert!(down(&o));
        w.borrow_mut().plugged = true;
        assert!(e.poll(t + REOPEN_DELAY / 2, 0).is_empty(), "too early");
        assert!(up(&e.poll(t + REOPEN_DELAY, 0)));
    }

    #[test]
    fn write_error_reports_and_reopens() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M9696)), t);
        w.borrow_mut().fail_writes = true;
        let o = e.on_msg(In::Tx(vec![0xC0, 0x20, 0xC0]), t);
        assert_eq!(o[0], Out::TxDone(TxResult::Error));
        assert!(down(&o));
        w.borrow_mut().fail_writes = false;
        assert!(up(&e.poll(t + REOPEN_DELAY, 0)));
    }

    #[test]
    fn short_report_is_an_error_like_the_dll() {
        let (mut e, w) = rig(true);
        let t = Instant::now();
        e.on_msg(In::Config(cfg(Mode::M9696)), t);
        w.borrow_mut().input.push_back(Ok(vec![1, 2, 3]));
        assert!(down(&e.poll(t, 0)));
    }

    #[test]
    fn flexnet_kernel_warns_or_refuses() {
        let w = Rc::new(RefCell::new(Wire {
            plugged: true,
            ..Default::default()
        }));
        let t = Instant::now();
        // Warn (default): one warning, then open anyway.
        let mut e = Engine::new(MockOpener(w.clone()), Probe(vec!["FlexNet-Controller"]));
        let o = e.on_msg(In::Config(cfg(Mode::M9696)), t);
        assert!(matches!(o[0], Out::Log(Level::Warning, _)) && up(&o));
        // Our own shim made the mutex: no warning.
        let mut e = Engine::new(MockOpener(w.clone()), Probe(vec!["FlexNet-Controller"]));
        let o = e.on_msg(
            In::Config(Config {
                own_shim: true,
                ..cfg(Mode::M9696)
            }),
            t,
        );
        assert!(!o.iter().any(|m| matches!(m, Out::Log(..))) && up(&o));
        // Refuse mode: not opened.
        let mut e = Engine::new(MockOpener(w.clone()), Probe(vec!["Global\\FlexNet Kernel"]));
        let o = e.on_msg(
            In::Config(Config {
                refuse_on_flexnet: true,
                ..cfg(Mode::M9696)
            }),
            t,
        );
        assert!(matches!(o[0], Out::Device(DeviceState::Refused, _)));
        assert!(!e.is_open());
    }
}
