# FluxNet 26-12-01-rc.3 (release candidate)

**Install guides:** [English](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.3/docs/install-guide.en.md)
· [Deutsch](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.3/docs/install-guide.de.md):
download, install, configure and run FluxNet, step by step.

## Changes since rc.2

- **Routing stability.** Fixed an inter-node routing-link flood that could
  occur between two FluxNet nodes. Malformed AX.25 callsigns, including invalid
  FIND destinations and neighbour entries, are rejected without crashing
  the station or discarding its routing table.
- **Port selection and digipeating.** A frame may cross ports only when
  repeating is enabled on both ports, including when its next digipeater is
  the node call. Repetition preserves control fields and information,
  including FRMR diagnostics. Static routes, directly heard stations and
  the user's own callsign on onward connections are supported. With the
  optional node port-SSID profile, the node selects the output port,
  rewrites the return-path SSID, inserts required routing neighbours and
  joins independent AX.25 links for through SABM connections.
- **Connected neighbour routing.** With node port SSIDs, neighbours negotiate
  uncompressed PID CE routing links, measure RTT, take turns exchanging
  destination ranges and propagate withdrawals. Alternate routes can take
  over when the preferred route disappears. Mode `a` enables automatic
  discovery with a short initial connection guard. Mode `y` allows direct input
  on a port without an assigned node SSID. Port-heard entries are persisted
  on orderly shutdown.
- **Node users and FIND.** The node accepts connects after their incoming
  digipeater path has arrived. With port SSIDs, FIND can poll explicit
  search paths and report returning DM responses. CONNECT reports acceptance,
  busy, failure and reconnection on the existing user link. Bare CONNECT
  (or CONVERS) opens numbered conversation channels shared across ports,
  including private messages and an optional inactivity limit.
- **6PACK and serial ports.** The host sends the 6PACK ring address assignment
  and reports the reply or lack of it. Decode failures are counted and
  logged. Serial device symlinks are resolved on reconnect, a missing port
  is retried rather than stopping the station, and 6PACK TX, RX and carrier
  state are cleared on modem recovery. A missing TX-done report times out
  after 20 seconds. Physical 6PACK interoperability still needs testing.
- **AXUDP.** Peers specified by name are looked up again while the station
  runs, so changed DNS records can take effect without restarting.
- **Documentation.** Updated both install guides, the user manual, the
  sample configuration and the compatibility matrix to describe the
  implemented behavior and its measured scope.

**Internet and radio ports:** enabling repeating on both an AXUDP and a radio
port can put AXUDP frames on air. A logged-in node user can independently open
an onward link using CONNECT. Enable automatic discovery only on ports where
you want the station to announce itself and initiate new routing connections.

Existing node configurations without assigned `node_ssid` values retain
their established routing policy and command grammar. To enable the newer
profile, assign at least one `[[port]]` a `node_ssid` within the node's served
SSID range, and review the port permissions and neighbour configuration.
See the [node manual](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.3/docs/user-manual.md#7-running-a-node-the-optional-flux_node-app).

## Verification

A live 2002 FlexNet/32 node under Windows 11 x64 was exercised through three
local AXUDP ports. FluxNet matched all 55 measured non-banner output frames
in the forwarding, joined-link, onward-connect, FIND and conversation
exchanges. In one case the relative order of outputs on separate ports
differed. FluxNet uses its own identification banner.

A separate live uncompressed routing-link exchange verified automatic
discovery, hello and RTT traffic, route announcements, a third station's
connection and alternate-route selection after withdrawal. The original
received the updated metric, then returned to its addressed-SSID fallback
after the last candidate was withdrawn. The discovery guard was tested on
two fresh opens without an external transport delay.

The umbrella suite passed 829 checks locally, including the measured
forwarding vectors, IP and DAMA replay suites and the discovery regressions.
These loopback measurements cover the tested exchanges. The known
limitations below describe the remaining gaps.

## What is in it

FluxNet is a 64-bit AX.25 packet-radio station, router and node for Linux,
macOS and Windows. It offers the following features.

- **Transports:** KISS over TCP and serial, RMNC and SMACK link checksums,
  6PACK, AXUDP and raw AXIP, and the AATiS AS296 USB modem. Several ports
  can run simultaneously.
- **Connected mode, routing and node:** AX.25 v2 modulo-8 links, digipeating,
  inter-node routing and an optional connectable node.
- **DAMA and channel access:** DAMA master and slave, shared-transmitter
  turns, configurable port modes and carrier-sense/backoff support.
- **IP over AX.25:** datagram and connected mode, ARP, VJ header compression,
  configurable forwarding, host TUN/utun/Wintun interfaces and persistent
  editable route settings.
- **FlexNet application API on Windows:** an optional compatibility layer
  for legacy 32-bit FlexNet applications such as Paxon. The installer can
  import an existing FlexNet channel configuration for review.
- **WA8DED host mode:** compatible terminal programs, including TNT, can
  connect over TCP or through a pseudo-terminal on Linux and macOS.
- **Web console:** ports, links, monitor, editable IP routes and trace view.

## Downloads and getting started

| File | For |
|---|---|
| `FluxNet-Setup-x64.exe` | Windows 10/11 x64 installer (service and/or tray launcher) |
| `fluxnet-26-12-01-rc.3-windows-x64.zip` | Windows x64 portable folder |
| `fluxnet-26-12-01-rc.3-linux-x86_64.tar.gz` | Linux on 64-bit PCs |
| `fluxnet-26-12-01-rc.3-linux-arm64.tar.gz` | Linux on 64-bit ARM (e.g. Raspberry Pi 4/5, 64-bit OS) |
| `fluxnet-26-12-01-rc.3-macos-arm64.tar.gz` | macOS on Apple silicon |
| `SHA256SUMS` | SHA-256 checksums of the five packages |

- **Windows:** run the installer, or unpack the zip and start
  `flux_launcher.exe`. Configure your own callsign and transports in
  `station.toml`.
- **Linux / macOS:** unpack the tarball, edit `station.toml`, and run
  `./start`. Optional parts (AXIP, IP over AX.25, the AS296 on Linux)
  need a one-time privileged setup as explained in the install guide.

## Known limitations

- **Node interoperability:** the verified profile is uncompressed.
  Compression, exact retry timing, some routing and congestion cases,
  administrative commands, complete command-shell parity and on-air
  verification remain incomplete. The legacy profile cannot report remote
  FIND results. Search results in the port-SSID profile are uncorrelated hints.
- **Radio hardware:** a field report confirms AS296 receive, transmit and
  digipeating at 9600 bit/s. Serial KISS and 6PACK TNC interoperability remain
  unconfirmed. The node's new routing behavior has been tested over local
  AXUDP and still needs RF testing.
- **DAMA:** verified over AXUDP only. See the [compatibility matrix](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.3/docs/compatibility.md)
  for the measured vectors and documented deviations.
- **Linux:** the bundles are built on Ubuntu 24.04. Older distributions
  may require a local build.
- **Unsigned binaries:** Windows SmartScreen may show a warning. On macOS,
  Gatekeeper may require clearing quarantine after unpacking, as described
  in the install guide.
- **Packaging:** no Intel Mac package, `.deb` or `.pkg` yet. Raw AXIP
  is supported on Linux and macOS only. IPv6 is not carried over AX.25.

## License

FluxNet is released under the BSD 3-Clause License (`LICENSE`). Bundled
third-party components and their licences are listed in
`THIRD-PARTY-NOTICES.md`.
