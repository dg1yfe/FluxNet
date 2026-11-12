//! `flux_pty <symlink path>`: a pty for a terminal program that expects a
//! serial TNC (macOS, Linux).
//!
//! Port protocol (`packet: 4`; first byte = tag):
//! * core -> sidecar: `01 bytes` (write them to the terminal side);
//! * sidecar -> core: `81 bytes` (read from it), `82 state` (1 = a program
//!   has the terminal open and sent something, 0 = it closed it), `83 path`
//!   (the terminal device the symlink points to, once at start).
//!
//! The symlink is replaced only if it is a symlink; it is removed on exit.
//! A session starts with the first bytes after the terminal side was closed.

//! Pseudo-ttys do not exist on Windows; there host mode is TCP only.

#[cfg(unix)]
mod unix {
    use std::ffi::{CStr, CString};
    use std::io::{Read, Write};
    use std::os::fd::RawFd;
    use std::sync::mpsc;
    use std::time::Duration;

    fn frame(out: &mut impl Write, body: &[u8]) -> std::io::Result<()> {
        out.write_all(&(body.len() as u32).to_be_bytes())?;
        out.write_all(body)?;
        out.flush()
    }

    fn open_pty() -> Result<(RawFd, String), String> {
        // SAFETY: plain libc calls; the descriptor is ours.
        unsafe {
            let m = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
            if m < 0 {
                return Err(format!("posix_openpt: {}", std::io::Error::last_os_error()));
            }
            if libc::grantpt(m) != 0 || libc::unlockpt(m) != 0 {
                return Err(format!(
                    "grantpt/unlockpt: {}",
                    std::io::Error::last_os_error()
                ));
            }
            let name = libc::ptsname(m);
            if name.is_null() {
                return Err(format!("ptsname: {}", std::io::Error::last_os_error()));
            }
            let path = CStr::from_ptr(name).to_string_lossy().into_owned();
            // raw, no flow control. Set through the master: the settings belong
            // to the pair and survive the terminal side's closes (a program that
            // opens the device may still set its own).
            let mut t: libc::termios = std::mem::zeroed();
            if libc::tcgetattr(m, &mut t) == 0 {
                libc::cfmakeraw(&mut t);
                t.c_iflag &= !(libc::IXON | libc::IXOFF);
                libc::tcsetattr(m, libc::TCSANOW, &t);
            }
            Ok((m, path))
        }
    }

    fn link(path: &str, target: &str) -> Result<(), String> {
        let p = std::path::Path::new(path);
        if let Ok(meta) = std::fs::symlink_metadata(p) {
            if meta.file_type().is_symlink() {
                let _ = std::fs::remove_file(p);
            } else {
                return Err(format!(
                    "{path} exists and is not a symlink; not touching it"
                ));
            }
        }
        if let Some(dir) = p.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        std::os::unix::fs::symlink(target, p).map_err(|e| format!("symlink {path}: {e}"))
    }

    enum Ev {
        Read(Vec<u8>),
        Open(bool),
    }

    pub fn main() {
        let path = match std::env::args().nth(1) {
            Some(p) => p,
            None => {
                eprintln!("usage: flux_pty <symlink path>");
                std::process::exit(2);
            }
        };
        let (master, target) = match open_pty() {
            Ok(v) => v,
            Err(e) => {
                eprintln!("flux_pty: {e}");
                std::process::exit(1);
            }
        };
        if let Err(e) = link(&path, &target) {
            eprintln!("flux_pty: {e}");
            std::process::exit(1);
        }
        let cpath = CString::new(path.clone()).unwrap();

        let (tx, rx) = mpsc::channel::<Ev>();
        // terminal side -> core; a read error (EIO) means nobody has it open
        std::thread::spawn(move || {
            let mut open = false;
            let mut buf = [0u8; 4096];
            loop {
                // SAFETY: reading into our buffer.
                let n = unsafe { libc::read(master, buf.as_mut_ptr().cast(), buf.len()) };
                if n > 0 {
                    if !open {
                        open = true;
                        let _ = tx.send(Ev::Open(true));
                    }
                    if tx.send(Ev::Read(buf[..n as usize].to_vec())).is_err() {
                        return;
                    }
                } else {
                    if open {
                        open = false;
                        let _ = tx.send(Ev::Open(false));
                    }
                    std::thread::sleep(Duration::from_millis(50));
                }
            }
        });

        // writer: events -> stdout
        std::thread::spawn(move || {
            let mut out = std::io::stdout().lock();
            let _ = frame(&mut out, &[&[0x83][..], target.as_bytes()].concat());
            for ev in rx {
                let body = match ev {
                    Ev::Read(b) => [&[0x81][..], &b].concat(),
                    Ev::Open(o) => vec![0x82, o as u8],
                };
                if frame(&mut out, &body).is_err() {
                    std::process::exit(0);
                }
            }
        });

        // core -> terminal side; stdin EOF ends the sidecar
        let mut stdin = std::io::stdin().lock();
        loop {
            let mut len = [0u8; 4];
            if stdin.read_exact(&mut len).is_err() {
                break;
            }
            let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
            if stdin.read_exact(&mut body).is_err() {
                break;
            }
            if let Some((&0x01, data)) = body.split_first() {
                let mut off = 0;
                while off < data.len() {
                    // SAFETY: writing from our buffer.
                    let n = unsafe {
                        libc::write(master, data[off..].as_ptr().cast(), data.len() - off)
                    };
                    if n <= 0 {
                        break;
                    }
                    off += n as usize;
                }
            }
        }
        // SAFETY: removing our own symlink.
        unsafe { libc::unlink(cpath.as_ptr()) };
    }
}

#[cfg(unix)]
fn main() {
    unix::main()
}

#[cfg(not(unix))]
fn main() {
    eprintln!("flux_pty: no pseudo-ttys on this OS; use host mode over TCP");
    std::process::exit(2);
}
