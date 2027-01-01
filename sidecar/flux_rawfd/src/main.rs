//! `flux_rawfd <unix-socket-path>`: the privileged helper of the AXIP channel,
//! Unix only (`unix.rs`). Windows opens its raw sockets without it; there the
//! crate builds to a stub.

#[cfg(unix)]
mod unix;

#[cfg(unix)]
fn main() {
    unix::main()
}

#[cfg(not(unix))]
fn main() {
    eprintln!("flux_rawfd: not used on this OS");
    std::process::exit(2);
}
