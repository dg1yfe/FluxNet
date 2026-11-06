//! `flux_tun`: the IP-over-AX.25 TUN sidecar, spawned by the FluxNet core
//! (`FluxChannel.IP.Tun`) as an Erlang Port (`packet: 4`, msg.rs). It attaches
//! to the configured TUN device, passes IPv4 datagrams both ways, drops and
//! counts IPv6 and other packets, and exits when stdin closes.

use std::io::{Read, Write};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use flux_tun::msg::{self, In, Level, Out, State, Stats};
use flux_tun::tun;

enum Ev {
    In(In),
    Bad(String),
    Eof,
}

fn writer(rx: mpsc::Receiver<Out>) {
    let mut out = std::io::stdout().lock();
    for m in rx {
        let body = msg::encode(&m);
        let ok = out
            .write_all(&(body.len() as u32).to_be_bytes())
            .and_then(|_| out.write_all(&body))
            .and_then(|_| out.flush());
        if ok.is_err() {
            std::process::exit(0);
        }
    }
}

fn reader(tx: mpsc::Sender<Ev>) {
    let mut stdin = std::io::stdin().lock();
    loop {
        let mut len = [0u8; 4];
        let mut ok = stdin.read_exact(&mut len).is_ok();
        let mut body = Vec::new();
        if ok {
            body = vec![0u8; u32::from_be_bytes(len) as usize];
            ok = stdin.read_exact(&mut body).is_ok();
        }
        if !ok {
            let _ = tx.send(Ev::Eof);
            return;
        }
        let ev = match msg::decode(&body) {
            Ok(m) => Ev::In(m),
            Err(e) => Ev::Bad(e),
        };
        if tx.send(ev).is_err() {
            return;
        }
    }
}

fn main() {
    let (out_tx, out_rx) = mpsc::channel::<Out>();
    std::thread::spawn(move || writer(out_rx));
    let (ev_tx, ev_rx) = mpsc::channel();
    std::thread::spawn(move || reader(ev_tx));

    let stats = Arc::new(Mutex::new(Stats::default()));
    let mut dev: Option<Arc<Box<dyn tun::Tun>>> = None;

    // Report the counters every 10 s while they change.
    {
        let (stats, out_tx) = (stats.clone(), out_tx.clone());
        std::thread::spawn(move || {
            let mut last = Stats::default();
            loop {
                std::thread::sleep(Duration::from_secs(10));
                let now = *stats.lock().unwrap();
                if now != last {
                    last = now;
                    if out_tx.send(Out::Stats(now)).is_err() {
                        return;
                    }
                }
            }
        });
    }

    for ev in ev_rx {
        match ev {
            Ev::Eof => {
                eprintln!("flux_tun: core closed the port (stdin EOF); exiting");
                std::process::exit(0);
            }
            Ev::Bad(e) => {
                let _ = out_tx.send(Out::Log(Level::Error, format!("bad message: {e}")));
            }
            Ev::In(In::Config {
                name,
                mtu,
                addrs,
                routes,
            }) => {
                if dev.is_some() {
                    let _ = out_tx.send(Out::Log(
                        Level::Warning,
                        "already attached; CONFIG ignored".into(),
                    ));
                    continue;
                }
                let setup = tun::Setup {
                    name,
                    mtu,
                    addrs,
                    routes,
                };
                match tun::open(&setup) {
                    Ok(t) => {
                        let t: Arc<Box<dyn tun::Tun>> = Arc::new(t);
                        let name = t.name();
                        let have = t.mtu();
                        if have.is_some_and(|m| m != mtu as u32) {
                            let _ = out_tx.send(Out::Log(
                                Level::Warning,
                                format!(
                                    "TUN {name} has MTU {}, the station expects {mtu}; set it where the device is configured",
                                    have.unwrap()
                                ),
                            ));
                        }
                        spawn_tun_reader(t.clone(), out_tx.clone(), stats.clone());
                        let mtu_txt = have.map_or("?".into(), |m| m.to_string());
                        let _ =
                            out_tx.send(Out::State(State::Up, format!("{name} (MTU {mtu_txt})")));
                        dev = Some(t);
                    }
                    Err(e) => {
                        let _ = out_tx.send(Out::State(State::Refused, e));
                    }
                }
            }
            Ev::In(In::Packet(p)) => {
                let mut s = stats.lock().unwrap();
                match (&dev, msg::ip_version(&p)) {
                    (Some(t), Some(4)) => match t.write(&p) {
                        Ok(_) => s.tx += 1,
                        Err(e) => {
                            let _ =
                                out_tx.send(Out::Log(Level::Warning, format!("TUN write: {e}")));
                        }
                    },
                    (Some(_), _) => s.other_dropped += 1,
                    (None, _) => {}
                }
            }
        }
    }
}

fn spawn_tun_reader(t: Arc<Box<dyn tun::Tun>>, out: mpsc::Sender<Out>, stats: Arc<Mutex<Stats>>) {
    std::thread::spawn(move || {
        let mut buf = vec![0u8; 65536];
        loop {
            match t.read(&mut buf) {
                Ok(0) => continue,
                Ok(n) => {
                    let p = &buf[..n];
                    let mut s = stats.lock().unwrap();
                    match msg::ip_version(p) {
                        Some(4) => {
                            s.rx += 1;
                            drop(s);
                            if out.send(Out::Packet(p.to_vec())).is_err() {
                                return;
                            }
                        }
                        Some(6) => s.v6_dropped += 1,
                        _ => s.other_dropped += 1,
                    }
                }
                Err(e) => {
                    let _ = out.send(Out::State(State::Down, format!("TUN read: {e}")));
                    return;
                }
            }
        }
    });
}
