# FluxNet 26-12-01-rc.2 (release candidate)

**Install guides:** [English](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.2/docs/install-guide.en.md)
· [Deutsch](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.2/docs/install-guide.de.md):
download, install, configure and run FluxNet, step by step.

## Changes since rc.1

- **Install guides** for end users, in English and German, linked from these notes and the
  README.
- **Service templates:** the systemd unit and the launchd plist now match the bundle: unpack the
  bundle as `/opt/fluxnet`; the launcher is `/opt/fluxnet/fluxnet/bin/fluxnet`, the config
  `/opt/fluxnet/station.toml`. The Linux service keeps its data in `/var/lib/fluxnet`; the macOS
  one keeps data and log in `/opt/fluxnet`.
- **AXUDP example port:** the example `station.toml` uses port 10093 like the documentation (93
  needs privileges on Linux and macOS).
- **`SHA256SUMS`:** the release now carries the SHA-256 checksums of all its files.
- **Documented configuration keys:** `paclen`, `[ip] enabled`, `[[port]] id` and `name` are in
  the manual's key table; the example and the docs spell the 6PACK type `6pack` (`sixpack` is
  still accepted).

FluxNet is a packet-radio station for Linux, macOS and Windows: an AX.25 stack,
router and node compatible with FlexNet networks and with FlexNet/32
applications, written in Elixir with small native helpers. It runs on 64-bit
systems as one self-contained bundle, as a service or from a terminal, with a
web console.

This is the second release candidate. Please report what works and what does
not; the known limitations are listed below.

## What is in it

- **Transports:** KISS over TCP (Direwolf, soundmodems, UZ7HO) and over serial
  (hardware TNCs, with the RMNC and SMACK link checksums), 6PACK, AXUDP and raw
  AXIP, and the AATiS AS296 USB modem. Several ports at once; FlexNet's channel
  access (carrier sense, backoff) on the serial and USB ports.
- **AX.25 connected mode, routing and node:** AX.25 v2 links, digipeating, the
  FlexNet inter-node routing exchange and FlexNet search, and an optional node
  with its own command set that relays connects between ports.
- **DAMA:** a port can be a DAMA master (port mode `m`), polling its stations in
  turn; any other port becomes a DAMA slave when a master polls it.
- **Port mode letters:** `x` (TX off), `-` (port off), `s` (shared transmitter),
  `u` (refuse a DAMA master), `m` (DAMA master), `d` (full duplex), `c` (RMNC
  checksum), set in the configuration or by applications.
- **IP over AX.25:** datagram and connected mode, ARP, VJ header compression,
  forwarding between radio stations within a configurable scope, a host
  interface (TUN on Linux, utun on macOS, Wintun on Windows), and routes that
  can be changed while the station runs (web console or API) and are kept
  across restarts.
- **FlexNet application API (Windows):** unmodified 32-bit FlexNet applications
  run against FluxNet through its own `flxapi32.dll` and a FlexNet-API server.
  An installer option sets this up and can import an existing FlexNet channel
  configuration.
- **WA8DED host mode:** terminal programs written for a TNC with that host mode,
  such as TNT, attach over TCP or, on Linux and macOS, a pseudo-terminal.
- **Web console:** on `http://localhost:8080`: ports, links, the monitor, the IP
  gateway and its routes (editable), a trace view.

## Downloads and getting started

| File | For |
|---|---|
| `FluxNet-Setup-x64.exe` | Windows 10/11 x64, installer (service and/or tray launcher) |
| `fluxnet-26-12-01-rc.2-windows-x64.zip` | Windows x64, the same as a copy-and-run folder |
| `fluxnet-26-12-01-rc.2-linux-x86_64.tar.gz` | Linux on 64-bit PCs |
| `fluxnet-26-12-01-rc.2-linux-arm64.tar.gz` | Linux on 64-bit ARM (e.g. Raspberry Pi 4/5, 64-bit OS) |
| `fluxnet-26-12-01-rc.2-macos-arm64.tar.gz` | macOS on Apple silicon |
| `SHA256SUMS` | the SHA-256 checksums of all these files |

- **Windows:** run the installer, or unpack the zip and double-click
  `flux_launcher.exe`. Edit `station.toml` first (your call, your TNC).
- **Linux / macOS:** unpack the tarball, edit `station.toml`, run `./start`.
  Optional parts (AXIP, IP over AX.25, the AS296 on Linux) need a one-time step
  as root; the station itself runs as a normal user.

Step by step: the install guide ([English](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.2/docs/install-guide.en.md),
[Deutsch](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.2/docs/install-guide.de.md)). The user
manual (`docs/user-manual.md`) has the details: §2.4 for the Linux and macOS bundles, §3 for the
configuration, §6 for running FluxNet as a service.

## Known limitations

- **No tests with real radio hardware yet.** FluxNet has been tested against
  software counterparts (soundmodems, AXUDP links, other FluxNet stations);
  KISS, 6PACK and AS296 on real TNCs and modems are still to be tried.
- **DAMA is verified over AXUDP only**, not yet on a radio channel.
- **The Linux bundles are built on Ubuntu 24.04** and use the system's C library
  and OpenSSL; an older distribution may not run them (build your own with
  `dist/build.sh`).
- **The binaries are not signed.** Windows SmartScreen may warn before the
  installer runs ("More info" → "Run anyway"). macOS Gatekeeper blocks
  downloaded programs that are not notarised; after unpacking, clear the
  quarantine flag once:

  ```sh
  xattr -dr com.apple.quarantine fluxnet-26-12-01-rc.2-macos-arm64
  ```
- There is no macOS bundle for Intel Macs and no `.deb` or `.pkg` package yet.

## License

FluxNet is released under the BSD 3-Clause License (`LICENSE`). Bundled
third-party components and their licences are listed in
`THIRD-PARTY-NOTICES.md`.
