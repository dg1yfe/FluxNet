//! FluxNet privileged fd-passing helper.
//!
//! FluxNet's core runs unprivileged, but the **AXIP** channel needs a raw IP
//! socket (AF_INET / SOCK_RAW, protocol 93 = "AX.25"), whose creation the kernel
//! gates on `CAP_NET_RAW` (Linux) or root (macOS/BSD). Rather than run the whole
//! BEAM privileged, this tiny helper is the *only* component that carries the
//! privilege: it opens the raw socket, hands the file descriptor to the core over
//! a Unix-domain socket via `SCM_RIGHTS`, waits until the core has taken it (the
//! core closes the connection), and exits. The passed fd keeps working
//! in the (unprivileged) core after this process is gone — using an already-open
//! raw socket needs no privilege.
//!
//! Usage: `flux_rawfd <unix-socket-path> [--udp]`
//!   * connects to the AF_UNIX stream socket the core is listening on at
//!     `<unix-socket-path>` and sends it the raw-socket fd.
//!   * `--udp` opens an ordinary UDP socket bound to an ephemeral loopback port
//!     instead of the raw socket (needs no privilege) and prints the port — this
//!     lets the fd-passing path be tested without `CAP_NET_RAW`/root.
//!
//! Grant it the privilege at install time, e.g.
//!   Linux:  `sudo setcap cap_net_raw+ep /path/to/flux_rawfd`
//!   macOS:  `sudo chown root /path/to/flux_rawfd && sudo chmod u+s /path/to/flux_rawfd`
//!
//! Kept dependency-light (only `libc`) and small, since it is the privileged bit.

use std::ffi::CString;
use std::mem;
use std::os::fd::RawFd;

const AX25_IP_PROTO: libc::c_int = 93;

fn die(msg: &str) -> ! {
    eprintln!("flux_rawfd: {msg} (errno {})", errno());
    std::process::exit(1);
}

fn errno() -> i32 {
    std::io::Error::last_os_error().raw_os_error().unwrap_or(0)
}

pub fn main() {
    let args: Vec<String> = std::env::args().collect();
    let path = match args.get(1) {
        Some(p) if !p.starts_with("--") => p.clone(),
        _ => {
            eprintln!("usage: flux_rawfd <unix-socket-path> [--udp]");
            std::process::exit(2);
        }
    };
    let udp = args.iter().any(|a| a == "--udp");

    // SAFETY: a linear sequence of libc socket calls, each return value checked.
    unsafe {
        let fd = if udp { open_udp() } else { open_raw() };
        send_fd(&path, fd);
    }
}

/// Open the AX.25 raw IP socket (the real job). Needs CAP_NET_RAW/root.
unsafe fn open_raw() -> RawFd {
    let s = libc::socket(libc::AF_INET, libc::SOCK_RAW, AX25_IP_PROTO);
    if s < 0 {
        die("socket(AF_INET, SOCK_RAW, 93) failed — need CAP_NET_RAW or root");
    }
    println!("ok");
    s
}

/// Open an unprivileged UDP socket bound to an ephemeral loopback port and print
/// the port — used only to test the fd-passing path without privilege.
unsafe fn open_udp() -> RawFd {
    let s = libc::socket(libc::AF_INET, libc::SOCK_DGRAM, 0);
    if s < 0 {
        die("socket(AF_INET, SOCK_DGRAM) failed");
    }
    let mut addr: libc::sockaddr_in = mem::zeroed();
    addr.sin_family = libc::AF_INET as libc::sa_family_t;
    addr.sin_addr.s_addr = 0x7f00_0001u32.to_be(); // 127.0.0.1, network order
    addr.sin_port = 0;
    let len = mem::size_of::<libc::sockaddr_in>() as libc::socklen_t;
    if libc::bind(s, &addr as *const _ as *const libc::sockaddr, len) < 0 {
        die("bind(127.0.0.1:0) failed");
    }
    let mut got: libc::sockaddr_in = mem::zeroed();
    let mut glen = len;
    libc::getsockname(s, &mut got as *mut _ as *mut libc::sockaddr, &mut glen);
    println!("{}", u16::from_be(got.sin_port));
    s
}

/// Connect to the core's Unix listener and hand it `fd` via SCM_RIGHTS.
unsafe fn send_fd(path: &str, fd: RawFd) {
    let c = libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0);
    if c < 0 {
        die("socket(AF_UNIX) failed");
    }

    let mut un: libc::sockaddr_un = mem::zeroed();
    un.sun_family = libc::AF_UNIX as libc::sa_family_t;
    let cpath = CString::new(path).unwrap_or_else(|_| die("path contains NUL"));
    let bytes = cpath.as_bytes_with_nul();
    if bytes.len() > un.sun_path.len() {
        die("unix socket path too long");
    }
    for (i, &b) in bytes.iter().enumerate() {
        un.sun_path[i] = b as libc::c_char;
    }
    let ulen = mem::size_of::<libc::sockaddr_un>() as libc::socklen_t;
    if libc::connect(c, &un as *const _ as *const libc::sockaddr, ulen) < 0 {
        die("connect to core's unix socket failed");
    }

    // One data byte alongside the ancillary fd (some kernels require a nonempty iov).
    let mut iobuf = *b"F";
    let mut iov = libc::iovec {
        iov_base: iobuf.as_mut_ptr() as *mut libc::c_void,
        iov_len: 1,
    };

    let space = libc::CMSG_SPACE(mem::size_of::<RawFd>() as libc::c_uint) as usize;
    let mut cbuf = vec![0u8; space];

    let mut msg: libc::msghdr = mem::zeroed();
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cbuf.as_mut_ptr() as *mut libc::c_void;
    msg.msg_controllen = space as _;

    let cmsg = libc::CMSG_FIRSTHDR(&msg);
    if cmsg.is_null() {
        die("CMSG_FIRSTHDR returned null");
    }
    (*cmsg).cmsg_level = libc::SOL_SOCKET;
    (*cmsg).cmsg_type = libc::SCM_RIGHTS;
    (*cmsg).cmsg_len = libc::CMSG_LEN(mem::size_of::<RawFd>() as libc::c_uint) as _;
    std::ptr::copy_nonoverlapping(
        &fd as *const RawFd as *const u8,
        libc::CMSG_DATA(cmsg),
        mem::size_of::<RawFd>(),
    );

    if libc::sendmsg(c, &msg, 0) < 0 {
        die("sendmsg(SCM_RIGHTS) failed");
    }

    // Keep our copy of `fd` open until the core has received its own. If the only
    // reference is the one in flight, macOS may take the socket for garbage as soon
    // as any Unix socket closes, and shuts down its receive side for good: the core
    // then gets a socket that is permanently at end-of-file. The core closes the
    // connection after receiving; if it dies, the kernel does, so this always ends.
    let mut b = 0u8;
    loop {
        let n = libc::read(c, &mut b as *mut u8 as *mut libc::c_void, 1);
        if n == 0 || (n < 0 && errno() != libc::EINTR) {
            break;
        }
    }
}
