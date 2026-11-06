# flux_tun — the IP-over-AX.25 TUN sidecar

`flux_tun` moves IPv4 datagrams between an operating-system TUN device and the FluxNet core
(`FluxChannel.IP.Gateway`), which carries them over AX.25 (RFC 1226: PID `0xCC`, ARP `0xCD`). The
core spawns it as an Erlang Port and talks to it over stdin/stdout; it exits when stdin closes.

## Backends
| OS | Status | How |
|---|---|---|
| Linux | done | our own minimal backend: open `/dev/net/tun`, `TUNSETIFF` with `IFF_TUN \| IFF_NO_PI` (one bare IP packet per read/write), via `libc`. It attaches to a **persistent** device owned by the FluxNet user, so it needs no root or capability at run time |
| macOS | done | `tun-rs` on a `utun`. Creating one needs root, so the **setuid helper `flux_tun_helper`** creates it, sets it up from the root-owned `/etc/fluxnet/tun.conf`, passes the descriptor back over a Unix socket (`SCM_RIGHTS`) and exits; `flux_tun` adopts it (`tun-rs` strips and adds the 4-byte address-family header) |
| Windows | done | `tun-rs` on a **Wintun** adapter, in the Windows service (SYSTEM may create adapters). The adapter gets `[ip] address` (as /32), the IPv4 MTU from CONFIG (576 by default; Windows refuses less, and an MTU that does not take is an error, never Wintun's 65535) and on-link routes for `[ip] host_routes`; they last as long as `flux_tun` runs |

The backends sit behind the `tun::Tun` trait. `tun-rs` (Apache-2.0) is pinned and used on macOS
and Windows only; the Linux build depends on `libc` alone.

## Linux setup (once, as root; the installer's job)
```sh
ip tuntap add dev fluxnet0 mode tun user fluxnet      # persistent, owned by the station's user
ip addr add 44.130.63.47/32 dev fluxnet0               # the host's AMPRNet address
ip link set fluxnet0 mtu 576 up                        # RFC 791 minimum; FluxNet fragments to 256
ip route add 44.130.0.0/16 dev fluxnet0                # what goes to the radio (never all of 44/8)
sysctl -w net.ipv6.conf.fluxnet0.disable_ipv6=1        # no IPv6 over AX.25
```
Address, MTU and routes need `CAP_NET_ADMIN`, so they are configured here, not at run time;
`flux_tun` only checks the MTU and warns if it differs from `[ip] mtu`. To survive reboots, use
the distribution's network configuration (e.g. a systemd-networkd `.netdev` with
`[Tun] User=fluxnet` and a `.network` file).

## macOS setup (once, as root; the installer's job)
The helper is the only privileged part. It takes nothing from its caller: no arguments, no
environment, only descriptor 3 (the socket it answers on). The utun's address, MTU and routes
come from one root-owned file, so a user who may run the helper still cannot route arbitrary
prefixes into it.
```sh
sudo chown root:staff flux_tun_helper      # group: the FluxNet user's group
sudo chmod 4750 flux_tun_helper            # setuid root, runnable by that group only
sudo mkdir -p /etc/fluxnet
sudo tee /etc/fluxnet/tun.conf >/dev/null <<'CONF'
address = 44.130.63.47      # the host's AMPRNet address
mtu     = 576
route   = 44.130.0.0/16     # what goes to the radio (repeat per prefix; never all of 44/8)
CONF
sudo chmod 0644 /etc/fluxnet/tun.conf      # root-owned, writable by root only (checked)
```
`peer = …` sets the point-to-point peer address (default: the address itself). `flux_tun` finds
the helper next to itself, or at `$FLUX_TUN_HELPER`. Each start creates a fresh `utunN`; it goes
away when `flux_tun` exits.

## Windows setup
Nothing to set up by hand beyond the station's config: the installer puts `wintun.dll` (the
prebuilt, signed DLL from wintun.net, version 0.14.1, hash-checked at build time) next to
`flux_tun.exe`, and the service (SYSTEM) creates the adapter at start. `flux_tun` looks for
`wintun.dll` next to itself, or at `$FLUX_TUN_WINTUN`. Running the station outside the service
(as a normal user) fails with "needs the Windows service / admin rights".
```toml
[ip]
address     = "44.130.63.47"
tun         = "FluxNet"              # the adapter's name
host_routes = ["44.130.0.0/16"]      # routed to the adapter (Windows only)
```

## Port protocol
`packet: 4` framing; first byte = tag; integers big-endian. Source of truth: `src/msg.rs`; the
Elixir side is `FluxChannel.IP.Tun`.

| Tag | Direction | Body |
|---|---|---|
| `01` CONFIG | core → | `name_len:u8 name mtu:u16 [n:u8 (addr:4 plen:u8)×n m:u8 (net:4 plen:u8)×m]`: open the TUN; the optional tail (the host's addresses, the prefixes routed to the device) is applied by the Windows backend only |
| `02` PACKET | core → | one IPv4 datagram to write (anything else is dropped and counted) |
| `81` PACKET | → core | one IPv4 datagram read from the TUN |
| `82` STATE | → core | `state info`: 0 down, 1 up, 2 refused (with the reason and a setup hint) |
| `83` STATS | → core | `rx tx v6_dropped other_dropped` (u32 each), every 10 s while they change |
| `85` LOG | → core | `level text` |

IPv6 (and anything that is not IPv4) read from the TUN is dropped and counted: AX.25 has no PID
for it.

## Tests
- `cargo test`: the Port protocol and the helper's config file.
- `tests/linux-tun-selftest.sh <flux_tun> [user]` (Linux, run as root): creates a persistent TUN
  for an unprivileged user, then as that user attaches, injects an ICMP echo request and expects
  the kernel's echo reply back through the sidecar; attaching to a device of another owner must be
  refused. It runs in CI and in a container
  (`docker run --cap-add NET_ADMIN --device /dev/net/tun …`).
- `tests/macos-utun-selftest.sh <flux_tun> <flux_tun_helper> <user>` (macOS, with sudo):
  installs the helper setuid root and a test `/etc/fluxnet/tun.conf` (it refuses to run if one
  exists), then as the user gets the echo reply through a real utun and reads a datagram the host
  sends into it; a group-writable config must make the helper refuse. CI: the `ip-macos`
  workflow, started by hand only (`gh workflow run ip-macos.yml`; macOS runners are expensive).
- `tests/windows-wintun-selftest.ps1 <flux_tun.exe>` (Windows, elevated): fetches and
  hash-checks `wintun.dll`, then gets the echo reply and the host's datagram through a real Wintun
  adapter. CI: the `ip-windows` job.
