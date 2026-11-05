# flux_tun — the IP-over-AX.25 TUN sidecar

`flux_tun` moves IPv4 datagrams between an operating-system TUN device and the FluxNet core
(`FluxChannel.IP.Gateway`), which carries them over AX.25 (RFC 1226: PID `0xCC`, ARP `0xCD`). The
core spawns it as an Erlang Port and talks to it over stdin/stdout; it exits when stdin closes.

## Backends
| OS | Status | How |
|---|---|---|
| Linux | **phase 1** | our own minimal backend: open `/dev/net/tun`, `TUNSETIFF` with `IFF_TUN \| IFF_NO_PI` (one bare IP packet per read/write), via `libc`. It attaches to a **persistent** device owned by the FluxNet user, so it needs no root or capability at run time |
| macOS | later | `utun` (4-byte address-family header per packet); creation needs root, so a privileged helper will create it and pass the fd |
| Windows | later | Wintun, in the Windows service (SYSTEM) |

The backend sits behind the `tun::Tun` trait, so it can be swapped for a crate (`tun-rs` covers
all three platforms and can adopt a passed fd) without touching the rest.

## Linux setup (once, as root; the installer's job)
```sh
ip tuntap add dev fluxnet0 mode tun user fluxnet      # persistent, owned by the station's user
ip addr add 44.130.63.47/32 dev fluxnet0               # the host's AMPRNet address
ip link set fluxnet0 mtu 256 up
ip route add 44.130.0.0/16 dev fluxnet0                # what goes to the radio (never all of 44/8)
sysctl -w net.ipv6.conf.fluxnet0.disable_ipv6=1        # no IPv6 over AX.25
```
Address, MTU and routes need `CAP_NET_ADMIN`, so they are configured here, not at run time;
`flux_tun` only checks the MTU and warns if it differs from `[ip] mtu`. To survive reboots, use
the distribution's network configuration (e.g. a systemd-networkd `.netdev` with
`[Tun] User=fluxnet` and a `.network` file).

## Port protocol
`packet: 4` framing; first byte = tag; integers big-endian. Source of truth: `src/msg.rs`; the
Elixir side is `FluxChannel.IP.Tun`.

| Tag | Direction | Body |
|---|---|---|
| `01` CONFIG | core → | `name_len:u8 name mtu:u16`: attach to that TUN |
| `02` PACKET | core → | one IPv4 datagram to write (anything else is dropped and counted) |
| `81` PACKET | → core | one IPv4 datagram read from the TUN |
| `82` STATE | → core | `state info`: 0 down, 1 up, 2 refused (with the reason and a setup hint) |
| `83` STATS | → core | `rx tx v6_dropped other_dropped` (u32 each), every 10 s while they change |
| `85` LOG | → core | `level text` |

IPv6 (and anything that is not IPv4) read from the TUN is dropped and counted: AX.25 has no PID
for it.

## Tests
- `cargo test`: the Port protocol.
- `tests/linux-tun-selftest.sh <flux_tun> [user]` (Linux, run as root): creates a persistent TUN
  for an unprivileged user, then as that user attaches, injects an ICMP echo request and expects
  the kernel's echo reply back through the sidecar; attaching to a device of another owner must be
  refused. It runs in CI and in a container
  (`docker run --cap-add NET_ADMIN --device /dev/net/tun …`).
