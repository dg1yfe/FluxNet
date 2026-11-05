//! TUN backends. Phase 1: Linux, attaching to a **persistent** TUN device that
//! the installer created for the FluxNet user (`ip tuntap add dev fluxnet0
//! mode tun user <user>`), so no root or capability is needed at run time. The
//! device's address, routes and MTU are configured at install time as well.

use std::io;

/// An attached TUN device: packets without any header (Linux `IFF_NO_PI`).
pub trait Tun: Send + Sync {
    /// Read one packet (blocking). Returns its length.
    fn read(&self, buf: &mut [u8]) -> io::Result<usize>;
    /// Write one packet.
    fn write(&self, pkt: &[u8]) -> io::Result<usize>;
    /// The device's MTU, if known.
    fn mtu(&self) -> Option<u32>;
}

/// Attach to the TUN device `name`.
pub fn open(name: &str) -> Result<Box<dyn Tun>, String> {
    imp::open(name)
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

    pub fn open(name: &str) -> Result<Box<dyn Tun>, String> {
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
    }
}

#[cfg(not(target_os = "linux"))]
mod imp {
    use super::Tun;

    pub fn open(_name: &str) -> Result<Box<dyn Tun>, String> {
        Err(format!(
            "no TUN backend for {} yet (Linux only in this release)",
            std::env::consts::OS
        ))
    }
}
