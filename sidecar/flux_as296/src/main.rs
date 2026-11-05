//! `flux_as296`: the AS296 modem sidecar. Spawned by the FluxNet core
//! (`FluxChannel.AS296`) as an Erlang Port; talks `packet: 4` on stdin/stdout
//! (msg.rs) and exits when stdin closes.
//!
//! `FLUX_AS296_FAKE=loopback` replaces the HID device with the loopback fake
//! (fake.rs), for tests without hardware.

use std::io::{Read, Write};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::{Duration, Instant};

use flux_as296::conflict::SystemProbe;
use flux_as296::engine::{ConflictProbe, Engine, Opener};
use flux_as296::fake::LoopbackOpener;
use flux_as296::hid::HidOpener;
use flux_as296::msg::{self, In, Level, Out};

/// How long one poll waits for an input report while the device is open, and
/// how long the loop sleeps for a core message while it is not.
const TICK_MS: u64 = 10;

enum Event {
    Msg(In),
    Bad(String),
    Eof,
}

fn send(out: &mut impl Write, m: &Out) {
    let body = msg::encode(m);
    let ok = out
        .write_all(&(body.len() as u32).to_be_bytes())
        .and_then(|_| out.write_all(&body))
        .and_then(|_| out.flush());
    if ok.is_err() {
        // stdout gone: the core is gone too.
        std::process::exit(0);
    }
}

fn reader(tx: mpsc::Sender<Event>) {
    let mut stdin = std::io::stdin().lock();
    loop {
        let mut len = [0u8; 4];
        if stdin.read_exact(&mut len).is_err() {
            let _ = tx.send(Event::Eof);
            return;
        }
        let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
        if stdin.read_exact(&mut body).is_err() {
            let _ = tx.send(Event::Eof);
            return;
        }
        let ev = match msg::decode(&body) {
            Ok(m) => Event::Msg(m),
            Err(e) => Event::Bad(e.0),
        };
        if tx.send(ev).is_err() {
            return;
        }
    }
}

fn run<O: Opener, P: ConflictProbe>(mut engine: Engine<O, P>, rx: mpsc::Receiver<Event>) -> ! {
    let mut stdout = std::io::stdout().lock();
    loop {
        // Core messages first (TX latency), without blocking while open.
        let ev = if engine.is_open() {
            rx.try_recv().map_err(|e| match e {
                mpsc::TryRecvError::Empty => RecvTimeoutError::Timeout,
                mpsc::TryRecvError::Disconnected => RecvTimeoutError::Disconnected,
            })
        } else {
            rx.recv_timeout(Duration::from_millis(TICK_MS))
        };
        match ev {
            Ok(Event::Msg(m)) => {
                for o in engine.on_msg(m, Instant::now()) {
                    send(&mut stdout, &o);
                }
                continue;
            }
            Ok(Event::Bad(e)) => send(
                &mut stdout,
                &Out::Log(Level::Error, format!("bad message: {e}")),
            ),
            Ok(Event::Eof) | Err(RecvTimeoutError::Disconnected) => {
                eprintln!("flux_as296: core closed the port (stdin EOF); exiting");
                std::process::exit(0);
            }
            Err(RecvTimeoutError::Timeout) => {}
        }
        for o in engine.poll(Instant::now(), TICK_MS as i32) {
            send(&mut stdout, &o);
        }
    }
}

fn main() {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || reader(tx));
    match std::env::var("FLUX_AS296_FAKE").as_deref() {
        Ok("loopback") => run(Engine::new(LoopbackOpener, SystemProbe), rx),
        Ok(other) => {
            eprintln!("flux_as296: unknown FLUX_AS296_FAKE={other:?} (only \"loopback\")");
            std::process::exit(2);
        }
        Err(_) => run(Engine::new(HidOpener::default(), SystemProbe), rx),
    }
}
