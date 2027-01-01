<p align="center"><img src="docs/logo.svg" alt="FluxNet logo" width="140"></p>

# FluxNet

**Packet radio on today's computers: an AX.25 station, digipeater and node in the spirit of FlexNet.**

**English** · [Deutsch](README.de.md)

**[Download](https://github.com/dg1yfe/FluxNet/releases)** ·
**[Installation guide](docs/install-guide.en.md)** ·
**[Report a problem](https://github.com/dg1yfe/FluxNet/issues)**

FluxNet is newly written packet-radio software for Windows, Linux and macOS (64-bit). It brings much
of what you know from PC/FlexNet and FlexNet/32 to current computers. The goal is to work with
FlexNet stations and to be able to replace FlexNet. Not everything is there yet. It contains no
FlexNet code.

The name is a nod to the flux capacitor: a 1990s protocol carried into the present.

> **Status: release candidate 26-12-01-rc.5, for testing.**
> FluxNet runs, but it has hardly been tried on radio. **6PACK is confirmed on one TNC (a TNC2C).
> No KISS TNC is confirmed, and no connect over radio yet.** Try it on a quiet channel first and
> watch the log.

## What you can do with it

- **Digipeat**, on one port or from port to port.
- **Run a node:** others connect to your station and go on from there. `CONNECT`, `NODES`, `USERS`,
  `MHEARD`, `FIND` and `INFO` are there. With port SSIDs there are conversation channels too.
- **Run several ports at once**, for example 2 m, 70 cm and a link over the internet.
- **Use TNT:** to TNT, FluxNet looks like a TNC in host mode. That is how you connect and send
  beacons.
- **Keep using FlexNet programs on Windows**, for example Paxon (by Ulf Haueisen, DG1FAZ). Paxon is
  an independent program, not part of FluxNet and not included in it.
- **DAMA**, as master and as slave.
- **TCP/IP over AX.25** (IPv4).
- **Watch in the browser:** the web console shows ports, links, the node, monitor, trace and IP routes.
- **Take over old FlexNet settings:** the Windows installer turns them into a first draft of your
  configuration. Check it.

The downloads do not include a terminal of their own for connecting yet. Use TNT or a FlexNet
program for that.

![Trace in the FluxNet web console on Windows: frames with time, port, direction, callsigns, type and text](docs/images/console-trace.png)

*The trace in the browser: connect, text, disconnect and the routing frames between two nodes. (Test
setup with invented callsigns.)*

## What it runs on

| Computer | What works |
|---|---|
| Windows | Windows 10 (version 1511 or newer) or later, 64-bit. Installer or ZIP. |
| Linux | 64-bit PC or 64-bit ARM, for example a Raspberry Pi 4/5 with a 64-bit system. Older distributions may not run the packages. |
| macOS | Apple silicon (M1 or newer). |

Not covered: Windows 7 and 8, Intel Macs, 32-bit systems.

| Way on air or into the net | Note |
|---|---|
| **TNC with KISS** (serial) | also with RMNC or SMACK checksum; not yet confirmed on real hardware |
| **TNC with 6PACK** | confirmed on one TNC2C (receive, transmit, digipeating) |
| **Soundmodem** over KISS/TCP | tested with Direwolf, without a radio |
| **AATiS AS296** (USB modem) | there is one report from radio |
| **AXUDP** (internet) | how FlexNet/32 talks over the net too |
| **AXIP** (internet) | Linux and macOS only |

Other modems, for example BayCom, are not supported.

## What it looks like

![Overview page of the web console with two ports, three links, the monitor and the node line](docs/images/console-dashboard.png)

*The overview: ports, links, monitor and node. A user has connected to the node and gone on to a
neighbour node. (Test setup on one computer, with invented callsigns.)*

![IP page of the web console with two routes and the form to change them](docs/images/console-ip-routes.png)

*IP routes, editable while the station runs. (Test setup without a network adapter, hence "TUN
none".)*

## Get started in three steps

**1. Download.** Open the [releases page](https://github.com/dg1yfe/FluxNet/releases), take the
newest release (GitHub marks it as "Pre-release") and download the file for your system. On Windows
the easiest is `FluxNet-Setup-x64.exe`. The programs are not signed, so Windows and macOS warn you.
The [guide](docs/install-guide.en.md#3-installation) says how to carry on.

![Welcome page of the FluxNet installer on Windows](docs/images/windows-installer.png)

*The Windows installer.*

**2. Enter your callsign and TNC** in the file `station.toml`. An example for a KISS TNC:

```toml
mycall = "N0CALL-1"          # your callsign

[transport]
type   = "serial"
serial = "COM3"              # Linux e.g. /dev/ttyUSB0
speed  = 9600
```

For Direwolf, 6PACK, AS296 and AXUDP examples see the
[guide](docs/install-guide.en.md#4-first-configuration-stationtoml).

**3. Start** and open <http://localhost:8080> in a browser on the same computer. Linux and macOS:
`./start`. Windows: at your desk use the tray launcher, that is the "FluxNet" shortcut. For a station
that runs on its own, install the Windows service. It starts some minutes after Windows (4 to 11 in
our test machines).

![Right-click menu of the FluxNet tray launcher: Open Console, Start Station, Stop Station, Quit Launcher](docs/images/windows-tray-menu.png)

*The menu of the tray launcher on Windows. (Picture from rc.4: rc.5 also has "Edit station.toml".)*

<!-- PICTURE: Paxon on FluxNet (waits for a decision) -->

## What has been tested and what hasn't

**Tried:**

- **6PACK on a TNC2C** (a tester, rc.4, 9600 bit/s, Linux): receive, transmit, digipeating, and
  recovery after switching the TNC off and on or pulling the USB cable.
- **AS296 modem:** one report from radio at 9600 bit/s (receive, transmit, digipeating).
- **Direwolf 1.8.1:** connections over KISS/TCP, with an audio loopback instead of a radio.
- **A FlexNet node (FlexNet/32):** forwarding, connects, `FIND`, conversation channels and route
  exchange, over AXUDP on the bench only. For rc.5 the link between two nodes (restarts, cuts,
  calls that cross, routes) was compared again, the rest was not.
- **TNT 1.9.2:** host mode over TCP and over a virtual serial port.
- **TNC3 firmware in an emulator:** KISS, 6PACK and host mode, before the last link fixes.
- **DAMA:** over AXUDP and in simulation.
- **Paxon 2.00 (beta)** with rc.4 on Windows 11 (ARM): a connect to the node of a second station and
  node commands. With the node enabled in Paxon's own station, rc.4 could not connect to neighbour
  nodes; the fix in rc.5 has not been tried with Paxon yet. No other FlexNet program has been checked.
- **Windows service and installer fixes of rc.5:** in Windows 11 virtual machines, with test builds.

**Not tried yet:**

- KISS TNCs on real hardware, other 6PACK TNCs
- a connect over radio
- several radios on one TNC
- the node and DAMA on radio
- the AS607 variant of the AS296
- a real (X)Net as neighbour node

**Good to know:**

- If you enable digipeating on an internet port and on a radio port, partners on the internet can
  key your transmitter.
- The node still lacks commands, for example for administration. Compressed routing links to
  FlexNet nodes do not work, and path queries from neighbour nodes are not answered.

The full lists: [known issues](docs/known-issues.md) and
[compatibility with FlexNet](docs/compatibility.md).

## Report a problem

Open an [issue on GitHub](https://github.com/dg1yfe/FluxNet/issues) (you need a GitHub account).
"Works for me with this TNC" helps too. Please include:

- **Version:** in the file `VERSION` in the program folder
- **Computer and operating system**
- **TNC or modem**, with firmware, and how it is connected
- **Your `station.toml`** (first remove what should not be public, such as your partners' addresses)
- **The log.** Where to find it:
  [guide, troubleshooting](docs/install-guide.en.md#9-troubleshooting).
- **What you did, what happened** and what you expected

## For developers

FluxNet is a clean, from-scratch implementation of the AX.25 packet-radio stack, router and node,
written in **Elixir** on the BEAM with **Rust** for the native parts. It owns layers 2 and 3 itself
and needs no AX.25 support from the operating system.

- [Building and running from source](docs/user-manual.md#2-installing-and-building) ·
  [user manual](docs/user-manual.md) · [building the packages](dist/README.md)
- [Architecture](docs/architecture.md) · [module map](docs/stack.md) ·
  [decisions](docs/decisions.md) · [working rules](AGENTS.md)

The `mix` umbrella runs the full spine:

- **`flux_native`** (Rust NIFs): CRC-16/X-25, callsign codec, KISS framing + optional RMNC/SMACK
  link CRC, 6PACK codec — golden-vector gated.
- **`flux_core`**: AX.25 address/frame codec + the **L2 link as a `gen_statem`** — a fairly complete
  AX.25 v2.x connected mode: SABM/UA/DISC/DM, I-frames with V(S)/V(R)/V(A) and a k-window, **REJ**
  recovery (both directions), **RNR** flow control, a **timer-recovery** state with polled RR(P=1)
  enquiry up to N2, the **T3** idle keepalive, N(R) validation, P/F handling, **digipeating** (via
  paths with auto-reversal), **UI** beacons, and **adaptive T1** (SRTT + backoff, Karn's algorithm).
  Plus an **L3 distance-vector router** (`L3.Router`/`RouteTable`/`Protocol`). With node port SSIDs,
  routing neighbours use `L3.Peer` for connected PID CE exchange, probes, route turns and
  withdrawals. Through connections join two independent AX.25 links.
- **`flux_channel`**: six real transports behind one behaviour — **KISS-over-TCP** (`gen_tcp`;
  Direwolf, soundmodem, UZ7HO, or another node), **KISS-over-serial** (`circuits_uart`; hardware
  TNCs), **AXUDP** (`gen_udp`) and **AXIP** (raw `:socket`, IP proto 93; the raw socket comes from
  the tiny privileged `flux_rawfd` helper via `SCM_RIGHTS`, so the core stays unprivileged) for the
  internet-linked path — both carrying AX.25 with the CRC-16/X-25 FCS + source-address auth — and
  **6PACK-over-serial** (a 6PACK-compatible TNC; 6-bit packing + additive checksum), and the **AATiS AS296**
  USB modem — plus DAMA, the IP-over-AX.25 gateway, a
  `DigipeaterNode`, an in-memory loopback, and a shared-medium bus for tests.
- **`flux_client`**: an interactive terminal (`mix flux.client`) — connect, type, beacon, monitor.
- **`flux_station`**: the headless always-on **daemon** — a supervised channel (auto-reconnecting)
  + optional digipeater, packaged as a `mix release` and installable as a service.
- **`flux_node`** *(optional app)*: the node/BBS personality — answers connects to its SSID range
  with a command shell (INFO/NODES/USERS/MHEARD/CONNECT→relay/FIND). Omit it → a plain station (like a
  FlexNet install without `flxnod32.dll`).
- **`flux_hostmode`**: WA8DED host mode for TNC terminal programs such as TNT, over TCP or a
  pseudo-terminal.
- **`flux_web`**: the web console.

What has been measured, against what and on which state is in
[`docs/compatibility.md`](docs/compatibility.md). Local TCP and UDP tests include three-station
digipeating and routed connections.

### Try it from source

FluxNet can use KISS TNCs or soundmodems for radio access. With
[Direwolf](https://github.com/wb2osz/direwolf) running its KISS-over-TCP port (default 8001):

```console
$ mix flux.client --mycall N0CALL-1 --call DB0ABC --host 127.0.0.1 --port 8001 --monitor
FluxNet terminal — N0CALL-1 → DB0ABC via 127.0.0.1:8001
Type /connect to call, /help for commands, /quit to exit.
/connect
*** Connected to DB0ABC
...type to send; received text prints inline...
/quit
```

Or point it at a hardware TNC on a serial port:

```console
$ mix flux.client --mycall N0CALL-1 --call DB0ABC --serial /dev/ttyUSB0 --speed 9600
```

### Station config for development

Instead of long command lines, describe the station in a TOML file and pass `--config` (CLI flags
still override it). Machine-written state persists under `$FLUXNET_DATA` (default `~/.fluxnet`).

```toml
# station.toml
mycall = "N0CALL-1"
path   = ["DB0REL-1"]      # default digipeater path

[transport]
type = "tcp"               # "tcp" | "serial" | "axudp" | "axip" | "6pack"
host = "127.0.0.1"
port = 8001
# serial:  serial = "/dev/ttyUSB0"   speed = 9600
# crc = "rmnc"               # KISS link CRC (tcp/serial): "none" | "rmnc" | "smack"
# axudp:   port = 93                  peers = ["44.0.0.1:93"]
# axip:    peers = ["44.0.0.1"]       (see the flux_rawfd helper note below)
# AS296:   use a [[port]] entry with type = "as296" (install guide)
# 6pack:   serial = "/dev/ttyUSB0"    channel = 0   baud = 1200   (txd 25 unless set)
# several radios on one TNC: one [[port]] each, same serial or host:port, own channel

[timing]
t1 = 3000
t3 = 180000
n2 = 4
```

```console
$ mix flux.client --config station.toml --call DB0ABC
```

### Run as an always-on service

For an unattended station (e.g. a digipeater), run the **daemon** instead of the terminal. In dev:

```console
$ mix flux.station --config station.toml     # channel + optional digipeater, foreground
```

For production, build the release and install it as a service (systemd / launchd / Windows) — the
channel auto-reconnects, so it rides out the TNC restarting:

```console
$ MIX_ENV=prod mix release                   # → _build/prod/rel/fluxnet
$ FLUXNET_CONFIG=station.toml _build/prod/rel/fluxnet/bin/fluxnet start
```

Service unit files and per-OS install steps are in [`deploy/`](deploy/). Set `digipeat = true` in the
config to run a digipeater on the channel, or add a `[node]` section to auto-start the node
personality (router + FlexNet inter-node links + command shell):

```toml
[node]
call      = "DB0XYZ"
neighbors = ["DB0REL-1"]   # neighbour on the default port
```

For the port-SSID routing profile, assign `node_ssid` to a `[[port]]` in the served
range. Configure neighbours on their own ports. See the [node manual](docs/user-manual.md#7-running-a-node-the-optional-flux_node-app)
for routing links, FIND, conversation channels and discovery mode `a`.

#### AXIP: the `flux_rawfd` helper

AXIP needs a raw IP socket (proto 93), which requires `CAP_NET_RAW`/root. So the **core stays
unprivileged**, a tiny helper opens the socket and passes the file descriptor to the core over a Unix
socket (`SCM_RIGHTS`). Build it and grant *only the helper* the privilege:

```console
$ mix flux.rawfd                                   # builds → apps/flux_channel/priv/flux_rawfd
$ sudo setcap cap_net_raw+ep .../priv/flux_rawfd   # Linux
# macOS/BSD: sudo chown root .../flux_rawfd && sudo chmod u+s .../flux_rawfd
```

KISS, AXUDP, and 6PACK need none of this.

### Checked against Direwolf

FluxNet has been tested end-to-end against **Direwolf 1.8.1** — its KISS + AX.25 wire format is
modulated to real 1200-baud AFSK, demodulated, and round-tripped correctly. Two FluxNet stations
complete a full connected-mode QSO (SABM/UA · I/RR · DISC/UA) through Direwolf over a virtual audio
loopback, no radio required. Reproduce it with [`integration/direwolf/`](integration/direwolf/).

Building needs Elixir/OTP and a Rust toolchain: `mix deps.get && mix test`.

### Why this runtime

A packet stack is a soft-real-time, always-on system with many concurrent links: one small state
machine with timers per connection, under supervision. That is what the BEAM was built for
(telephone switches): one lightweight process per link, OTP `gen_statem` for the protocol state
machine, supervision trees for fault tolerance. Rust handles pure hot paths (CRC, framing, callsign
codec) as NIFs, and helpers that talk to hardware or to the operating system run as separate
processes. There is no AX.25 kernel driver; IP over AX.25 uses the operating system's TUN device
(Wintun on Windows). See [`docs/architecture.md`](docs/architecture.md).

### Repository layout

```
fluxnet/
  README.md            this file
  docs/                install guides, user manual, architecture, stack, decisions (FD-*),
                       compatibility, known issues
  apps/                Elixir umbrella apps:
    flux_core/           OTP: L2 gen_statem, L3 router, IP over AX.25 core, config, store
    flux_native/         Rust NIFs (rustler): CRC-16/X-25, callsign codec, AX.25/KISS framer, 6PACK
    flux_channel/        channel behaviour + KISS (serial/TCP), AXUDP/AXIP, 6PACK, AS296, IP gateway
    flux_client/         reference terminal + CLI (a modern flextalk)
    flux_station/        the always-on daemon / service
    flux_node/           the optional node/BBS personality
    flux_hostmode/       WA8DED host mode for TNC terminal programs such as TNT
    flux_web/            the web console
  sidecar/             Rust helpers, each its own process:
    flux_rawfd/          privileged fd-passing helper for AXIP raw sockets (FD-12)
    flux_tun/            the TUN sidecar for IP over AX.25 (Linux, macOS, Windows)
    flux_as296/          the AATiS AS296 USB modem
    flux_flexapi/        Windows: the FlexNet-API shim (legacy-client compatibility server)
    flux_pty/            macOS/Linux: the pseudo-tty for host mode
    flxapi32/            Windows: FluxNet's own client-side flxapi32.dll
    flux_launcher/       Windows: the tray launcher
  deploy/              systemd, launchd and Windows service files
  dist/                bundles and the Windows installer
  integration/         live interop runs (Direwolf)
  test/
    vectors/             golden input→output vectors (protocol facts) = the acceptance gate
```

## License and thanks

FluxNet is under the **BSD 3-Clause** license, see [`LICENSE`](LICENSE). Licences of bundled
components: [`THIRD-PARTY-NOTICES.md`](THIRD-PARTY-NOTICES.md).

FluxNet is an independent, **clean-room reimplementation of FlexNet** (PC/FlexNet on DOS,
FlexNet/32 on Windows). **FlexNet is the work of Gunter Jost (DK7WJ) and the FlexNet team.** Our
thanks go to them. FluxNet shares no code with FlexNet and carries no proprietary source, binaries
or code derived from them. It implements the same public protocol contracts (the open AX.25
specification; the published KISS, 6PACK and AXUDP/AXIP conventions), checked with golden test
vectors. See decision **FD-6** in [`docs/decisions.md`](docs/decisions.md).

The other programs named here are independent, not part of FluxNet and not included in it:

- **TNT** by Mark Wahl (DL4YBG), further developed by Matthias Hensler and others
- **Direwolf** by WB2OSZ
- **Paxon**, Copyright © 1996-2003 by Ulf Haueisen, DG1FAZ
