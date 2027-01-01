//! TUN backends, behind the `Tun` trait:
//!
//! * **Linux** (our own, via `libc`): attach to a **persistent** TUN device
//!   that the installer created for the FluxNet user (`ip tuntap add dev
//!   fluxnet0 mode tun user <user>`), so no root or capability is needed at
//!   run time. Address, routes and MTU are configured at install time too.
//! * **macOS** (`tun-rs`): a `utun` needs root to create, so the setuid helper
//!   `flux_tun_helper` creates it, sets it up from its root-owned
//!   configuration file, hands the open descriptor back over a Unix socket
//!   (`SCM_RIGHTS`) and exits; `flux_tun` adopts the descriptor.
//! * **Windows** (`tun-rs`, Wintun): in the Windows service (SYSTEM), which may
//!   create adapters; the adapter is set up from the CONFIG message.

use std::io;

/// What the core asks for (the CONFIG message).
#[derive(Clone, Debug, Default)]
pub struct Setup {
    /// Linux: the persistent device; Windows: the adapter's name; macOS:
    /// unused (the kernel names a utun `utunN`).
    pub name: String,
    pub mtu: u16,
    /// The host's addresses and the prefixes routed to the device. Applied
    /// only by the Windows backend.
    pub addrs: Vec<([u8; 4], u8)>,
    pub routes: Vec<([u8; 4], u8)>,
}

/// An attached TUN device: packets without any header (Linux `IFF_NO_PI`).
pub trait Tun: Send + Sync {
    /// Read one packet (blocking). Returns its length.
    fn read(&self, buf: &mut [u8]) -> io::Result<usize>;
    /// Write one packet.
    fn write(&self, pkt: &[u8]) -> io::Result<usize>;
    /// The device's MTU, if known.
    fn mtu(&self) -> Option<u32>;
    /// The device's name as the OS shows it.
    fn name(&self) -> String;
}

/// Open the TUN device for `setup`.
pub fn open(setup: &Setup) -> Result<Box<dyn Tun>, String> {
    imp::open(setup)
}

#[cfg(target_os = "linux")]
mod imp {
    use super::Tun;
    use std::ffi::CString;
    use std::io;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    const IFF_TUN: libc::c_short = 0x0001;
    const IFF_NO_PI: libc::c_short = 0x1000;
    // _IOW('T', 202, int)
    const TUNSETIFF: libc::c_ulong = 0x400454ca;

    #[repr(C)]
    struct IfReqFlags {
        name: [libc::c_char; libc::IFNAMSIZ],
        flags: libc::c_short,
        _pad: [u8; 22],
    }

    #[repr(C)]
    struct IfReqMtu {
        name: [libc::c_char; libc::IFNAMSIZ],
        mtu: libc::c_int,
        _pad: [u8; 20],
    }

    fn ifname(name: &str) -> Result<[libc::c_char; libc::IFNAMSIZ], String> {
        let c = CString::new(name).map_err(|_| "device name contains NUL")?;
        let b = c.as_bytes_with_nul();
        if b.len() > libc::IFNAMSIZ {
            return Err(format!(
                "device name {name:?} is longer than {} bytes",
                libc::IFNAMSIZ - 1
            ));
        }
        let mut out = [0 as libc::c_char; libc::IFNAMSIZ];
        for (o, &x) in out.iter_mut().zip(b) {
            *o = x as libc::c_char;
        }
        Ok(out)
    }

    pub struct LinuxTun {
        fd: OwnedFd,
        name: [libc::c_char; libc::IFNAMSIZ],
    }

    pub fn open(setup: &super::Setup) -> Result<Box<dyn Tun>, String> {
        let name = setup.name.as_str();
        let n = ifname(name)?;
        let path = CString::new("/dev/net/tun").unwrap();
        // SAFETY: plain syscalls on a path we own; the fd is wrapped at once.
        let raw = unsafe { libc::open(path.as_ptr(), libc::O_RDWR | libc::O_CLOEXEC) };
        if raw < 0 {
            return Err(format!("open /dev/net/tun: {}", io::Error::last_os_error()));
        }
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        let mut req = IfReqFlags {
            name: n,
            flags: IFF_TUN | IFF_NO_PI,
            _pad: [0; 22],
        };
        // SAFETY: TUNSETIFF takes a struct ifreq; ours has its layout.
        let r = unsafe { libc::ioctl(fd.as_raw_fd(), TUNSETIFF as _, &mut req) };
        if r < 0 {
            let e = io::Error::last_os_error();
            let hint = if e.raw_os_error() == Some(libc::EPERM) {
                format!(
                    " (create it for this user first: ip tuntap add dev {name} mode tun user $USER)"
                )
            } else {
                String::new()
            };
            return Err(format!("attach to TUN {name}: {e}{hint}"));
        }
        Ok(Box::new(LinuxTun { fd, name: n }))
    }

    impl Tun for LinuxTun {
        fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
            // SAFETY: reading into a buffer we own.
            let n = unsafe { libc::read(self.fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
            if n < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(n as usize)
            }
        }

        fn write(&self, pkt: &[u8]) -> io::Result<usize> {
            // SAFETY: writing from a buffer we own.
            let n = unsafe { libc::write(self.fd.as_raw_fd(), pkt.as_ptr().cast(), pkt.len()) };
            if n < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(n as usize)
            }
        }

        fn mtu(&self) -> Option<u32> {
            // SAFETY: SIOCGIFMTU on a throwaway datagram socket, no privilege needed.
            unsafe {
                let s = libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0);
                if s < 0 {
                    return None;
                }
                let mut req = IfReqMtu {
                    name: self.name,
                    mtu: 0,
                    _pad: [0; 20],
                };
                let r = libc::ioctl(s, libc::SIOCGIFMTU as _, &mut req);
                libc::close(s);
                (r >= 0).then_some(req.mtu as u32)
            }
        }

        fn name(&self) -> String {
            let bytes: Vec<u8> = self
                .name
                .iter()
                .take_while(|&&c| c != 0)
                .map(|&c| c as u8)
                .collect();
            String::from_utf8_lossy(&bytes).into_owned()
        }
    }
}

/// A `tun-rs` device (macOS, Windows).
#[cfg(any(target_os = "macos", target_os = "windows"))]
struct TunRs(tun_rs::SyncDevice);

#[cfg(any(target_os = "macos", target_os = "windows"))]
impl Tun for TunRs {
    fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
        self.0.recv(buf)
    }
    fn write(&self, pkt: &[u8]) -> io::Result<usize> {
        self.0.send(pkt)
    }
    fn mtu(&self) -> Option<u32> {
        self.0.mtu().ok().map(u32::from)
    }
    fn name(&self) -> String {
        self.0.name().unwrap_or_else(|_| "?".into())
    }
}

#[cfg(target_os = "macos")]
mod imp {
    use super::{Tun, TunRs};
    use std::io::{self, Read};
    use std::os::fd::{AsRawFd, RawFd};
    use std::os::unix::net::UnixStream;
    use std::os::unix::process::CommandExt;
    use std::path::PathBuf;
    use std::process::{Command, Stdio};

    /// `$FLUX_TUN_HELPER`, else `flux_tun_helper` next to this executable.
    fn helper_path() -> PathBuf {
        if let Some(p) = std::env::var_os("FLUX_TUN_HELPER") {
            return p.into();
        }
        std::env::current_exe()
            .ok()
            .and_then(|e| e.parent().map(|d| d.join("flux_tun_helper")))
            .unwrap_or_else(|| "flux_tun_helper".into())
    }

    /// The setup comes from the helper's root-owned file, not from `_setup`.
    pub fn open(_setup: &super::Setup) -> Result<Box<dyn Tun>, String> {
        let helper = helper_path();
        let (ours, theirs) = UnixStream::pair().map_err(|e| format!("socketpair: {e}"))?;
        let fd = theirs.as_raw_fd();
        let mut cmd = Command::new(&helper);
        cmd.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());
        // SAFETY: only async-signal-safe calls between fork and exec.
        unsafe {
            cmd.pre_exec(move || {
                if fd == 3 {
                    // dup2 onto itself keeps FD_CLOEXEC: clear it instead.
                    if libc::fcntl(3, libc::F_SETFD, 0) < 0 {
                        return Err(io::Error::last_os_error());
                    }
                } else if libc::dup2(fd, 3) < 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = cmd.spawn().map_err(|e| {
            format!(
                "start {}: {e} (install it root-owned, mode 4750, group of the FluxNet user)",
                helper.display()
            )
        })?;
        drop(theirs);
        let got = recv_fd(&ours);
        // The helper keeps its copy of the utun until we close this socket.
        drop(ours);
        let mut err = String::new();
        if let Some(mut e) = child.stderr.take() {
            let _ = e.read_to_string(&mut err);
        }
        let _ = child.wait();
        let (text, fd) = got.map_err(|e| format!("{}: {e}", helper.display()))?;
        match (fd, text.strip_prefix("OK ")) {
            (Some(fd), Some(_name)) => {
                // SAFETY: the helper passed us this descriptor; we own it now.
                let dev = unsafe { tun_rs::SyncDevice::from_fd(fd) }
                    .map_err(|e| format!("adopt utun: {e}"))?;
                Ok(Box::new(TunRs(dev)))
            }
            (fd, _) => {
                if let Some(fd) = fd {
                    // SAFETY: closing a descriptor we received and do not use.
                    unsafe { libc::close(fd) };
                }
                let why = text
                    .strip_prefix("ERR ")
                    .unwrap_or(&text)
                    .trim()
                    .to_string();
                let why = if why.is_empty() {
                    err.trim().to_string()
                } else {
                    why
                };
                Err(format!("{}: {why}", helper.display()))
            }
        }
    }

    /// One message with an optional SCM_RIGHTS descriptor.
    fn recv_fd(sock: &UnixStream) -> io::Result<(String, Option<RawFd>)> {
        let mut data = [0u8; 512];
        // room for one int in a control message
        let mut cbuf = [0u8; 64];
        let mut iov = libc::iovec {
            iov_base: data.as_mut_ptr().cast(),
            iov_len: data.len(),
        };
        // SAFETY: msghdr points at buffers that outlive the call.
        let mut msg: libc::msghdr = unsafe { std::mem::zeroed() };
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cbuf.as_mut_ptr().cast();
        msg.msg_controllen = cbuf.len() as _;
        let n = unsafe { libc::recvmsg(sock.as_raw_fd(), &mut msg, 0) };
        if n < 0 {
            return Err(io::Error::last_os_error());
        }
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "exited without an answer",
            ));
        }
        let mut fd = None;
        // SAFETY: walking the control messages the kernel filled in.
        unsafe {
            let mut c = libc::CMSG_FIRSTHDR(&msg);
            while !c.is_null() {
                if (*c).cmsg_level == libc::SOL_SOCKET && (*c).cmsg_type == libc::SCM_RIGHTS {
                    let p = libc::CMSG_DATA(c) as *const RawFd;
                    fd = Some(std::ptr::read_unaligned(p));
                }
                c = libc::CMSG_NXTHDR(&msg, c);
            }
        }
        Ok((
            String::from_utf8_lossy(&data[..n as usize]).into_owned(),
            fd,
        ))
    }
}

#[cfg(target_os = "windows")]
mod imp {
    use super::{Tun, TunRs};
    use std::net::Ipv4Addr;
    use std::path::PathBuf;
    use std::process::Command;

    /// `$FLUX_TUN_WINTUN`, else `wintun.dll` next to this executable.
    fn wintun_path() -> PathBuf {
        if let Some(p) = std::env::var_os("FLUX_TUN_WINTUN") {
            return p.into();
        }
        std::env::current_exe()
            .ok()
            .and_then(|e| e.parent().map(|d| d.join("wintun.dll")))
            .unwrap_or_else(|| "wintun.dll".into())
    }

    pub fn open(setup: &super::Setup) -> Result<Box<dyn Tun>, String> {
        let Some(&(first, _)) = setup.addrs.first() else {
            return Err("no [ip] address for the Wintun adapter".into());
        };
        let dll = wintun_path();
        if !dll.exists() {
            return Err(format!(
                "{} not found (the installer puts wintun.dll next to flux_tun.exe)",
                dll.display()
            ));
        }
        let dev = tun_rs::DeviceBuilder::new()
            .name(setup.name.clone())
            .description("FluxNet IP over AX.25")
            .wintun_file(dll.to_string_lossy().into_owned())
            .ipv4(Ipv4Addr::from(first), 32u8, None)
            .build_sync()
            .map_err(|e| {
                // ERROR_ACCESS_DENIED: not elevated / not the service
                let hint = if e.raw_os_error() == Some(5) {
                    " (needs the Windows service / admin rights)"
                } else {
                    ""
                };
                format!("create Wintun adapter {:?}: {e}{hint}", setup.name)
            })?;
        // The IPv4 MTU only: tun-rs's `mtu()` sets the IPv6 one as well, and
        // Windows refuses an IPv6 MTU below 1280 ("The parameter is
        // incorrect"); IPv6 is never carried anyway. Windows also refuses
        // IPv4 MTUs below 576. The MTU must take: an adapter left at Wintun's
        // 65535 would hand the station datagrams it has to refuse.
        dev.set_mtu(setup.mtu).map_err(|e| {
            format!(
                "set the adapter's IPv4 MTU to {}: {e} (Windows accepts 576 or more)",
                setup.mtu
            )
        })?;
        match dev.mtu() {
            Ok(m) if m == setup.mtu => {}
            Ok(m) => return Err(format!("the adapter's IPv4 MTU is {m}, not {}", setup.mtu)),
            Err(e) => return Err(format!("read the adapter's IPv4 MTU: {e}")),
        }
        for &(a, _) in &setup.addrs[1..] {
            dev.add_address_v4(Ipv4Addr::from(a), 32u8)
                .map_err(|e| format!("add address {}: {e}", Ipv4Addr::from(a)))?;
        }
        let ifx = dev.if_index().map_err(|e| format!("adapter index: {e}"))?;
        for &(net, len) in &setup.routes {
            add_route(ifx, Ipv4Addr::from(net), len)?;
        }
        Ok(Box::new(TunRs(dev)))
    }

    /// `C:\Windows\System32`, as Windows says it. The environment is not asked:
    /// whoever starts this program sets it, and it runs with full rights.
    fn system_dir() -> Result<PathBuf, String> {
        use std::os::windows::ffi::OsStringExt;
        #[link(name = "kernel32")]
        extern "system" {
            fn GetSystemDirectoryW(buffer: *mut u16, size: u32) -> u32;
        }
        let mut buf = [0u16; 260];
        // SAFETY: the buffer is as long as the size given.
        let n = unsafe { GetSystemDirectoryW(buf.as_mut_ptr(), buf.len() as u32) } as usize;
        if n == 0 || n >= buf.len() {
            return Err("Windows did not name its system folder".into());
        }
        Ok(std::ffi::OsString::from_wide(&buf[..n]).into())
    }

    /// An on-link route to the adapter, for this boot only (`store=active`).
    fn add_route(ifx: u32, net: Ipv4Addr, len: u8) -> Result<(), String> {
        let netsh = system_dir()?.join("netsh.exe");
        let out = Command::new(netsh)
            .args([
                "interface",
                "ipv4",
                "add",
                "route",
                &format!("prefix={net}/{len}"),
                &format!("interface={ifx}"),
                "nexthop=0.0.0.0",
                "store=active",
            ])
            .output()
            .map_err(|e| format!("netsh: {e}"))?;
        if out.status.success() {
            Ok(())
        } else {
            Err(format!(
                "route {net}/{len}: {}",
                String::from_utf8_lossy(&out.stdout).trim()
            ))
        }
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "windows")))]
mod imp {
    use super::Tun;

    pub fn open(_setup: &super::Setup) -> Result<Box<dyn Tun>, String> {
        Err(format!(
            "no TUN backend for {} (Linux, macOS and Windows only)",
            std::env::consts::OS
        ))
    }
}
