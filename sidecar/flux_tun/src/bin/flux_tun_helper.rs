//! `flux_tun_helper` (macOS): creates the FluxNet `utun` for `flux_tun`.
//!
//! Installed **setuid root**, owned `root:<FluxNet group>`, mode `4750`, so
//! only members of that group can run it. It takes nothing from its caller:
//! no arguments, no environment. The utun's address, MTU and routes come from
//! `/etc/fluxnet/tun.conf` alone (`helper_conf.rs`), which must belong to root
//! and be writable by root only (and so must `/etc/fluxnet`).
//!
//! Protocol: the caller passes one end of a Unix socket pair as descriptor 3.
//! The helper answers with one message, `OK <utun name>` with the utun's
//! descriptor attached (`SCM_RIGHTS`), or `ERR <reason>` without one. After
//! `OK` it keeps its own copy until the caller closes the socket, then exits.
//! The utun lives as long as the caller keeps the descriptor open.

#[cfg(target_os = "macos")]
fn main() -> std::process::ExitCode {
    macos::main()
}

#[cfg(not(target_os = "macos"))]
fn main() -> std::process::ExitCode {
    eprintln!("flux_tun_helper is for macOS only");
    std::process::ExitCode::from(2)
}

#[cfg(target_os = "macos")]
mod macos {
    use flux_tun::helper_conf::{self, HelperConf};
    use std::ffi::CString;
    use std::os::fd::{IntoRawFd, RawFd};
    use std::os::unix::fs::MetadataExt;
    use std::process::{Command, ExitCode};

    const SOCK: RawFd = 3;

    pub fn main() -> ExitCode {
        // SAFETY: fstat on a descriptor number into a struct we own.
        let is_sock = unsafe {
            let mut st: libc::stat = std::mem::zeroed();
            libc::fstat(SOCK, &mut st) == 0 && (st.st_mode & libc::S_IFMT) == libc::S_IFSOCK
        };
        if !is_sock {
            eprintln!("flux_tun_helper: run by flux_tun only (descriptor 3 is not a socket)");
            return ExitCode::from(2);
        }
        match run() {
            Ok((fd, name)) => {
                let ok = hand_over(SOCK, &format!("OK {name}"), fd);
                if ok {
                    ExitCode::SUCCESS
                } else {
                    ExitCode::from(1)
                }
            }
            Err(e) => {
                eprintln!("flux_tun_helper: {e}");
                send(SOCK, &format!("ERR {e}"), None);
                ExitCode::from(1)
            }
        }
    }

    fn run() -> Result<(RawFd, String), String> {
        // SAFETY: plain getters.
        if unsafe { libc::geteuid() } != 0 {
            return Err(
                "not running as root: install flux_tun_helper owned by root with mode 4750".into(),
            );
        }
        let conf = read_conf()?;
        let dev = tun_rs::DeviceBuilder::new()
            .ipv4(conf.address, 32u8, Some(conf.peer))
            .associate_route(false)
            .mtu(conf.mtu)
            .build_sync()
            .map_err(|e| format!("create utun: {e}"))?;
        let name = dev.name().map_err(|e| format!("utun name: {e}"))?;
        for &(net, len) in &conf.routes {
            route(&name, net, len)?;
        }
        Ok((dev.into_raw_fd(), name))
    }

    fn read_conf() -> Result<HelperConf, String> {
        let path = std::path::Path::new(helper_conf::PATH);
        for p in [path.parent().unwrap_or(path), path] {
            let m = std::fs::metadata(p).map_err(|e| format!("{}: {e}", p.display()))?;
            if m.uid() != 0 || m.mode() & 0o022 != 0 {
                return Err(format!(
                    "{} must belong to root and be writable by root only",
                    p.display()
                ));
            }
        }
        let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
        helper_conf::parse(&text).map_err(|e| format!("{}: {e}", path.display()))
    }

    /// `route -n add -net <prefix> -interface <utun>`, with a clean environment.
    fn route(ifname: &str, net: std::net::Ipv4Addr, len: u8) -> Result<(), String> {
        let out = Command::new("/sbin/route")
            .env_clear()
            .args([
                "-n",
                "add",
                "-net",
                &format!("{net}/{len}"),
                "-interface",
                ifname,
            ])
            .output()
            .map_err(|e| format!("/sbin/route: {e}"))?;
        if out.status.success() {
            Ok(())
        } else {
            Err(format!(
                "route {net}/{len}: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ))
        }
    }

    /// Send `fd` and close our copy only once the caller has its own, which it
    /// shows by closing the socket. If the only reference is the one in flight,
    /// macOS may shut down the receive side for good as soon as any Unix socket
    /// closes. At most 5 s: an older flux_tun waits for our exit instead.
    fn hand_over(sock: RawFd, text: &str, fd: RawFd) -> bool {
        let ok = send(sock, text, Some(fd));
        // SAFETY: poll and close on descriptors we own.
        unsafe {
            if ok {
                let mut p = libc::pollfd {
                    fd: sock,
                    events: libc::POLLIN,
                    revents: 0,
                };
                libc::poll(&mut p, 1, 5_000);
            }
            libc::close(fd);
        }
        ok
    }

    /// One message on `sock`, with `fd` attached if given.
    fn send(sock: RawFd, text: &str, fd: Option<RawFd>) -> bool {
        let data = CString::new(text.replace('\0', " ")).unwrap_or_default();
        let bytes = data.as_bytes();
        let mut iov = libc::iovec {
            iov_base: bytes.as_ptr() as *mut _,
            iov_len: bytes.len(),
        };
        let mut cbuf = [0u8; 64];
        // SAFETY: msghdr and control buffer outlive sendmsg; CMSG_* stay inside cbuf.
        unsafe {
            let mut msg: libc::msghdr = std::mem::zeroed();
            msg.msg_iov = &mut iov;
            msg.msg_iovlen = 1;
            if let Some(fd) = fd {
                let space = libc::CMSG_SPACE(std::mem::size_of::<RawFd>() as u32) as usize;
                msg.msg_control = cbuf.as_mut_ptr().cast();
                msg.msg_controllen = space as _;
                let c = libc::CMSG_FIRSTHDR(&msg);
                (*c).cmsg_level = libc::SOL_SOCKET;
                (*c).cmsg_type = libc::SCM_RIGHTS;
                (*c).cmsg_len = libc::CMSG_LEN(std::mem::size_of::<RawFd>() as u32) as _;
                std::ptr::write_unaligned(libc::CMSG_DATA(c) as *mut RawFd, fd);
            }
            libc::sendmsg(sock, &msg, 0) == bytes.len() as isize
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::net::UdpSocket;
        use std::os::fd::AsRawFd;
        use std::os::unix::net::UnixStream;
        use std::time::Duration;

        #[test]
        fn holds_the_descriptor_until_the_caller_closes() {
            let (ours, theirs) = UnixStream::pair().unwrap();
            let fd = UdpSocket::bind("127.0.0.1:0").unwrap().into_raw_fd();
            let t = std::thread::spawn(move || hand_over(theirs.as_raw_fd(), "OK utun9", fd));
            std::thread::sleep(Duration::from_millis(300));
            assert!(!t.is_finished(), "closed with the descriptor in flight");
            drop(ours);
            assert!(t.join().unwrap());
        }
    }
}
