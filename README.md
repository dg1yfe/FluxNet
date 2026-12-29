<p align="center"><img src="docs/logo.svg" alt="FluxNet logo" width="160"></p>

# FluxNet

**A modern, cross-platform AX.25 packet-radio stack — bridging packet radio's past to the present.**

**Installation guide:** [English](docs/install-guide.en.md) | [Deutsch](docs/install-guide.de.md)

FluxNet is a clean, from-scratch implementation of the classic AX.25 packet-radio protocol stack,
router and node — the kind of software that ran amateur-radio networks for decades — rebuilt for
64-bit Windows, Linux and macOS on a runtime designed for exactly this job.

The name is a nod to the **flux capacitor**: it's what makes packet radio time-travel possible,
carrying a 1990s protocol into the present without losing interoperability with the stations,
networks and even the original client applications that are still on the air.

Concretely, FluxNet is an independent, **clean-room reimplementation of FlexNet** — the classic
packet-radio stack, router and node software (PC/FlexNet on DOS, FlexNet/32 on Windows) by Gunter Jost
(DK7WJ) and the FlexNet team. The goal is to be a **wire-compatible replacement**: to talk to FlexNet
nodes, FlexNet-compatible TNCs and internet-linked FlexNet stations on the same networks, using the
same on-air and on-wire contracts — while sharing **none** of FlexNet's code. What FluxNet is
compatible with today, and at what level, is tracked honestly in
[`docs/compatibility.md`](docs/compatibility.md).

> **Status: a working AX.25 station** — connected mode, digipeating, an L3 router, and an optional
> node personality. The `mix` umbrella runs the full spine:
> - **`flux_native`** (Rust NIFs): CRC-16/X-25, callsign codec, KISS framing + optional RMNC/SMACK
>   link CRC, 6PACK codec — golden-vector gated.
> - **`flux_core`**: AX.25 address/frame codec + the **L2 link as a `gen_statem`** — a fairly complete
>   AX.25 v2.x connected mode: SABM/UA/DISC/DM, I-frames with V(S)/V(R)/V(A) and a k-window, **REJ**
>   recovery (both directions), **RNR** flow control, a **timer-recovery** state with polled RR(P=1)
>   enquiry up to N2, the **T3** idle keepalive, N(R) validation, P/F handling, **digipeating** (via
>   paths with auto-reversal), **UI** beacons, and **adaptive T1** (SRTT + backoff, Karn's algorithm).
>   Plus an **L3 distance-vector router** (`L3.Router`/`RouteTable`/`Protocol`). With node port SSIDs,
>   routing neighbours use `L3.Peer` for connected PID CE exchange, probes, route turns and
>   withdrawals. Through connections join two independent AX.25 links.
> - **`flux_channel`**: five real transports behind one behaviour — **KISS-over-TCP** (`gen_tcp`;
>   Direwolf, soundmodem, UZ7HO, or another node), **KISS-over-serial** (`circuits_uart`; hardware
>   TNCs), **AXUDP** (`gen_udp`) and **AXIP** (raw `:socket`, IP proto 93; the raw socket comes from
>   the tiny privileged `flux_rawfd` helper via `SCM_RIGHTS`, so the core stays unprivileged) for the
>   internet-linked path — both carrying AX.25 with the CRC-16/X-25 FCS + source-address auth — and
>   **6PACK-over-serial** (a 6PACK-compatible TNC; 6-bit packing + additive checksum) — plus a
>   `DigipeaterNode`, an in-memory loopback, and a shared-medium bus for tests.
> - **`flux_client`**: an interactive terminal (`mix flux.client`) — connect, type, beacon, monitor.
> - **`flux_station`**: the headless always-on **daemon** — a supervised channel (auto-reconnecting)
>   + optional digipeater, packaged as a `mix release` and installable as a service.
> - **`flux_node`** *(optional app)*: the node/BBS personality — answers connects to its SSID range
>   with a command shell (INFO/NODES/USERS/MHEARD/CONNECT→relay/FIND). Omit it → a plain station (like a
>   FlexNet install without `flxnod32.dll`).
>
> Local TCP and UDP tests include three-station digipeating and routed connections. Connected mode
> has been checked with Direwolf 1.8.1. Three-port AXUDP measurements against a live 2002 FlexNet
> node confirmed 55 non-banner output frames in forwarding, CONNECT, FIND and conversation exchanges.
> Uncompressed routing-link negotiation and routed traffic have also been measured over AXUDP.
> Radio-channel testing of the node and hardware TNC coverage remain limited.
> New to it? Start with the
> **[User Manual](docs/user-manual.md)**. For the design, see [`docs/architecture.md`](docs/architecture.md)
> and the module map in [`docs/stack.md`](docs/stack.md).

## Try it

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

### Station config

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
# 6pack:   serial = "/dev/ttyUSB0"    channel = 0   baud = 1200   (txd follows baud)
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

### Verified against Direwolf

FluxNet has been tested end-to-end against **Direwolf 1.8.1** — its KISS + AX.25 wire format is
modulated to real 1200-baud AFSK, demodulated, and round-tripped correctly. Two FluxNet stations
complete a full connected-mode QSO (SABM/UA · I/RR · DISC/UA) through Direwolf over a virtual audio
loopback, no radio required. Reproduce it with [`integration/direwolf/`](integration/direwolf/).
>
> **Build:** requires Elixir/OTP and a Rust toolchain. `mix deps.get && mix test`.

## What it is

- An **AX.25 Layer-2 engine** (connected-mode links with the full state machine, timers and
  retransmission), a **Layer-3 router/digipeater**, and **IP-over-AX.25** — all in user space, no
  kernel driver, no dependency on any OS-provided AX.25 stack.
- **Channels** for talking to the radio: **KISS** (over serial and TCP — Direwolf, soundmodems,
  hardware TNCs), **AXUDP** and **AXIP** (internet-linked nodes), and **6PACK** (over serial to a
  6PACK-compatible TNC), and the **AATiS AS296** USB modem — all selectable from the station config;
  other hardware modems later.
- On Windows, an optional **compatibility surface** that lets unmodified legacy 32-bit packet-radio
  client applications run on top of the FluxNet core.

## Why this runtime

The core is written in **Elixir** on the **BEAM** (the Erlang VM), with **Rust** for the few native
edges. A packet stack is a soft-real-time, always-on system with many concurrent links — one small
state machine with timers per connection, under supervision. That is precisely what the BEAM was
built for (telephone switches), so the fit is direct: one lightweight process per link, OTP
`gen_statem` for the protocol FSM, supervision trees for fault tolerance, and hot code upgrades for a
node that must stay on the air. Rust handles pure hot paths (CRC, framing, callsign codec) as NIFs
and the Windows compatibility shim as an isolated sidecar. See
[`docs/architecture.md`](docs/architecture.md).

## Repository layout

```
fluxnet/
  README.md            this file
  docs/                user manual, architecture, stack, decisions (FD-*), compatibility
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

## License

**BSD 3-Clause** — see [`LICENSE`](LICENSE). (Copyright line currently reads *"The FluxNet Authors"* —
substitute your name/callsign before publishing if you prefer a personal attribution.)

## Interoperability & provenance

FluxNet is an independent, **clean-room reimplementation of FlexNet** (PC/FlexNet / FlexNet/32, by
Gunter Jost DK7WJ and the FlexNet team). Its aim is to be a **compatible replacement** — to
interoperate with FlexNet nodes, stations and TNCs on the same networks — achieved by independently
implementing the same **public protocol contracts** (the open AX.25 specification; the published KISS,
6PACK and AXUDP/AXIP conventions), verified by golden test vectors. It shares **no code** with FlexNet
and carries no proprietary source, binaries, or code derived from them.

- **What is compatible today, and at what level** → [`docs/compatibility.md`](docs/compatibility.md).
- **Known issues and limitations** → [`docs/known-issues.md`](docs/known-issues.md).
- **The clean-room boundary** → the clean-room note in [`docs/architecture.md`](docs/architecture.md)
  and decision **FD-6** in [`docs/decisions.md`](docs/decisions.md).
