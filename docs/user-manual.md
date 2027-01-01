# FluxNet User Manual

*A friendly, practical guide for getting FluxNet on the air.*

Welcome! FluxNet is a modern, cross-platform **AX.25 packet-radio stack** — a clean, from-scratch
implementation of the kind of software that ran amateur packet networks for decades, rebuilt for
64-bit Windows, Linux and macOS. It speaks the same on-air protocol as the classic stations still out
there, so you can connect, chat, digipeat and route with the existing packet world.

This manual is written for a **ham-radio operator** and goes into detail. **To install and set up
FluxNet from a download, start with the install guide** ([English](install-guide.en.md),
[Deutsch](install-guide.de.md)): no `mix`, no build, just the release files. This manual also covers
building from source and the `mix` commands for that and for development. Every command, flag,
config key and default in it has been checked against the actual source; where something is planned
but not yet wired up, it says so plainly.

---

## Table of contents

1. [Introduction — what FluxNet can do](#1-introduction--what-fluxnet-can-do)
2. [Installing and building](#2-installing-and-building)
3. [Configuring your station (the TOML file)](#3-configuring-your-station-the-toml-file)
4. [The interactive terminal (`mix flux.client`)](#4-the-interactive-terminal-mix-fluxclient)
5. [Connecting to a radio](#5-connecting-to-a-radio)
6. [Running as an always-on service](#6-running-as-an-always-on-service)
7. [Running a node (the optional `flux_node` app)](#7-running-a-node-the-optional-flux_node-app)
8. [Troubleshooting](#8-troubleshooting)
9. [Glossary](#9-glossary)

---

## 1. Introduction — what FluxNet can do

FluxNet is a complete **user-space** AX.25 stack: it owns Layer 2 and Layer 3 itself and does not
depend on any operating-system AX.25 stack. Today it can:

| Capability | What it means for you |
|------------|-----------------------|
| **Connected-mode QSOs** | Reliable, acknowledged links (AX.25 v2.x, modulo-8): SABM/UA/DISC/DM, I-frames with a send window and RR acknowledgement, REJ error recovery, RNR flow control, timer recovery and the T3 idle keepalive. Type at one end, it appears at the other. |
| **Digipeating** | Repeat frames on behalf of other stations — either *via a path* on your own links, or as a standalone digipeater running unattended. |
| **UI beacons** | Send connectionless "unproto" frames (beacons, APRS-style traffic), optionally through a digipeater path. |
| **An L3 router** | A distance-vector router (split-horizon route exchange, accumulating metric, aging) that can exchange routes with a neighbour over a real connected link and splice ("relay") a routed CONNECT. |
| **An optional node** | A connectable command node/BBS personality (`flux_node`) that answers connects to its callsign, offers a command shell (INFO/NODES/USERS/MHEARD/CONNECT/FIND/BYE), routes connections and sends `FIND` queries. With node port SSIDs it can display returning DM results and provides conversation channels. It is optional — leave it out and you have a plain station. |
| **Real radios or none** | Use the KISS protocol with TNCs and soundmodems over **TCP** or **serial** (checked with Direwolf over TCP), reach internet-linked stations over **AXUDP / AXIP** (AX.25 over UDP or raw IP), or drive a **6PACK** serial TNC — or try the whole thing with **no radio at all** using the Direwolf + BlackHole audio loopback. |

**What you need**

- To **run** FluxNet: a downloaded release for your system (Windows installer or zip, Linux or macOS
  bundle; see the install guide or §2.4). Nothing else to install.
- To **build** FluxNet from source: an **Elixir / OTP** toolchain and a **Rust** toolchain. (An OTP
  release, once built, bundles the runtime and a precompiled native library, so a target machine that
  only *runs* the release needs neither.)
- A way onto the air: a **KISS TNC** or a **soundmodem** such as [Direwolf](https://github.com/wb2osz/direwolf).
- Or, just to try it: **Direwolf + a virtual audio loopback** (BlackHole on macOS, `snd-aloop` on
  Linux) — a full QSO with no radio. See [§5](#5-connecting-to-a-radio).

Here is the picture of a FluxNet station on the air:

```mermaid
flowchart LR
  you["You<br/>(mix flux.client<br/>or the daemon)"] -->|"AX.25 frames"| fx["FluxNet<br/>L2 link + L3 router"]
  fx -->|"KISS over TCP or serial"| tnc["TNC / soundmodem<br/>(Direwolf, UZ7HO, hardware)"]
  tnc -->|"AFSK / audio + PTT"| radio["Radio"]
  radio -->|"RF"| air(("The air / the network"))
```

FluxNet's job is everything from your keystrokes down to the KISS byte stream. It hands each frame
to the TNC or soundmodem at once: on KISS ports FluxNet does no channel access of its own and sends no
KISS parameter frames. The KISS spec (Chepponis/Karn 1987) puts carrier sense, p-persistence and
TXDELAY in the TNC, but whether your TNC's firmware does that is unverified; check its manual. The
radio owns the RF.

> **Status.** Connected-mode QSO has been checked with Direwolf 1.8.1. Digipeating, UI beacons,
> config/persistence, the terminal and daemon are implemented and have local tests. The transports
> include **KISS over TCP and serial**, **AXUDP** and **AXIP** (AX.25
> over UDP / raw IP; AXIP is **Unix-only** — on Windows use AXUDP, see [§5.4](#54-axudp-and-6pack)),
> and **6PACK** over serial — all selectable from the config — plus the **AATiS AS296** USB modem
> ([§5.5](#55-the-aatis-as296-usb-modem-and-the-as607)). **IP over AX.25** (datagram and connected
> mode, forwarding off by default) is described in [§5.7](#57-ip-over-ax25-tcpip-over-the-radio).
> The port-SSID node profile has been tested over AXUDP against a live 2002 FlexNet node, including
> forwarding, connected-neighbour routing, user CONNECT, FIND replies and conversations. Serial KISS
> and 6PACK are yet to be confirmed on physical TNCs. See [§5.4](#54-axudp-and-6pack) and
> [§7](#7-running-a-node-the-optional-flux_node-app) for details and limitations.

---

## 2. Installing and building

FluxNet is an Elixir **umbrella** project (several small apps under one roof). You have two ways to
run it: straight **from source** (best while you are learning it or developing), or as a **release**
(best for an always-on station — see [§6](#6-running-as-an-always-on-service)).

### 2.1 Get the code and dependencies

```console
$ cd fluxnet
$ mix deps.get
```

### 2.2 Run from source

Fetch dependencies once, then run the terminal or the daemon directly with `mix`:

```console
$ mix flux.client --mycall N0CALL-1 --call DB0ABC --host 127.0.0.1 --port 8001
```

Running from source compiles the small Rust native library (the CRC, callsign and KISS-framing hot
paths) the first time — this is why a **Rust toolchain** is needed to build. You can confirm
everything is healthy with the test suite:

```console
$ mix test
```

The suite includes unit, property and integration tests. Connected mode has been
checked with **Direwolf 1.8.1**.

### 2.3 Build a release (for a permanent station)

For an unattended station you build a self-contained OTP release once and run *that* — it bundles the
Erlang runtime **and** the precompiled native library, so the target host needs neither Elixir nor
Rust installed:

```console
$ MIX_ENV=prod mix release
# → _build/prod/rel/fluxnet
```

The release is named **`fluxnet`** and its launcher is `_build/prod/rel/fluxnet/bin/fluxnet`
(`bin\fluxnet.bat` on Windows). See [§6](#6-running-as-an-always-on-service) for installing it as a
service.

> **A release is native to its OS and CPU.** Build the release *on the same OS/architecture you will
> run it on* — build on Linux for Linux, macOS for macOS, Windows for Windows (or use a matching build
> host).

### 2.4 Install a downloaded bundle (Linux, macOS)

Each release has ready-made bundles next to the Windows installer:

| File | For |
|---|---|
| `fluxnet-<version>-linux-x86_64.tar.gz` | Linux on 64-bit PCs |
| `fluxnet-<version>-linux-arm64.tar.gz` | Linux on 64-bit ARM (e.g. a Raspberry Pi 4/5 with a 64-bit OS) |
| `fluxnet-<version>-macos-arm64.tar.gz` | macOS on Apple silicon |

A bundle is one self-contained directory: the station with its Erlang runtime and native library,
the sidecars for that OS (`flux_rawfd`, `flux_tun`, on macOS `flux_tun_helper`, `flux_pty`,
`flux_as296`), `station.toml`, the run scripts and a service template. Nothing else needs
installing. The Linux bundles are built on Ubuntu 24.04 and use the system's C library and OpenSSL,
so an older distribution may not run them; build your own with `dist/build.sh` there (§2.3).

```console
$ tar xzf fluxnet-26-12-01-rc.5-linux-x86_64.tar.gz
$ cd fluxnet-26-12-01-rc.5-linux-x86_64
$ $EDITOR station.toml            # your call, your TNC or soundmodem (§3)
$ ./start                         # foreground; ./stop, ./console; web console on :8080
```

The station runs as a normal user. Only some optional parts need a one-time step as root, and only
if you use them:

- **AXIP** (`type = "axip"`, §5.4): give the raw-socket helper its privilege, nothing else.
  Linux: `sudo setcap cap_net_raw+ep flux_rawfd`. macOS: `sudo chown root flux_rawfd && sudo chmod
  u+s flux_rawfd`. The station finds it next to `fluxnet/` (or at `$FLUXNET_RAWFD`).
- **IP over AX.25** (`[ip]`, §5.7): on Linux create the persistent TUN device for the station's
  user (`ip tuntap add dev fluxnet0 mode tun user <you>` plus address and routes); on macOS make
  `flux_tun_helper` setuid root and write `/etc/fluxnet/tun.conf`. Both are spelled out in §5.7.
- **The AS296 modem** on Linux: a udev rule for the device (§5.5).
- **Host mode over a pty** (`[[hostmode]] pty`, §6.5) needs nothing extra.

**After every update, on Linux and macOS:** use the helpers from the new bundle and repeat their
root step. A new file has neither the capability nor the setuid bit of the old one. This applies to
`flux_rawfd` (`setcap` on Linux, `chown`/`chmod` on macOS) and, on macOS, to `flux_tun_helper`
(§5.7). If you keep a helper elsewhere (`$FLUXNET_RAWFD`, `$FLUX_TUN_HELPER`), replace that copy
too: an old macOS helper can leave an AXIP port deaf. The Linux TUN device and
`/etc/fluxnet/tun.conf` stay as they are.

For an always-on station install the service unit from the bundle's `service/` folder (from
`deploy/` in the source tree): `fluxnet.service` for systemd on Linux,
`de.eligs.fluxnet.plist` for launchd on macOS. Point its paths at the bundle's directory, as
`service/README.txt` describes; §6.2 has the details.

---

## 3. Configuring your station (the TOML file)

You can pass everything on the command line, but the tidy way to describe a station is a small
**TOML** file that you hand-edit. Pass it with `--config`; any CLI flag you also give **overrides**
the file. The precedence, lowest to highest, is:

```
built-in defaults  <  your TOML file  <  command-line flags
```

### 3.1 A complete, annotated example

```toml
# station.toml — everything below is optional; unset keys fall back to the defaults.

mycall   = "N0CALL-1"      # your station callsign (with optional -SSID)
path     = ["DB0REL-1"]    # default digipeater path for connects/beacons (list of calls)
monitor  = false           # true = print every heard frame (same as --monitor)
digipeat = false           # true = run a digipeater on this channel (daemon; needs mycall)

[transport]
type = "tcp"               # "tcp" (KISS over TCP) or "serial" (KISS over a serial TNC)
host = "127.0.0.1"         # TCP: KISS host (e.g. Direwolf)
port = 8001                # TCP: KISS port
# serial = "/dev/ttyUSB0"  # serial: device path (COM3 on Windows). Presence implies serial.
# speed  = 9600            # serial: baud rate

[timing]
t1     = 3000              # ms  — base retransmit / acknowledgement timer
t3     = 180000            # ms  — idle keepalive timer
t1_max = 30000             # ms  — upper bound on the adaptive retransmit timeout (RTO)
n2     = 4                 # max retransmission attempts before giving up
```

### 3.2 Every key, its meaning and its default

| Key | Section | Type | Default | Meaning |
|-----|---------|------|---------|---------|
| `mycall` | *(top level)* | string | `"N0CALL"` | Your station callsign (`-SSID` allowed). |
| `path` | *(top level)* | list of strings | `[]` | Default digipeater path used for outgoing connects and beacons. |
| `monitor` | *(top level)* | boolean | `false` | Print all heard frames (the terminal's monitor). |
| `digipeat` | *(top level)* | boolean | `false` | Daemon: run a standalone digipeater on the channel (requires `mycall`). |
| `data_dir` | *(top level)* | string | `nil` | Reserved. See the note below — the data directory is currently set by `FLUXNET_DATA`, not by this key. |
| `type` | `[transport]` | `"tcp"` / `"serial"` / `"axudp"` / `"axip"` / `"6pack"` / `"as296"` (`[[port]]` only) | `"tcp"` | Which transport. If omitted, FluxNet infers `serial` when a `serial` device is given, else `tcp`. `"sixpack"` is accepted as another spelling of `"6pack"`; upper or lower case does not matter. A port with any other value is left out, with a warning in the log. |
| `host` | `[transport]` | string | `"127.0.0.1"` | KISS-over-TCP host. |
| `port` | `[transport]` | integer | `8001` | KISS-over-TCP port; for `axudp`, the **local UDP bind** port (93 is the AXUDP port but privileged). |
| `serial` | `[transport]` | string | `nil` | Serial device path (e.g. `/dev/ttyUSB0`, `COM3`) — for `serial` and `6pack`. A port of those types without it is left out, with a warning in the log. |
| `speed` | `[transport]` | integer | `9600` | Serial baud rate. |
| `crc` | `[transport]` | `"none"`/`"rmnc"`/`"smack"` | `"none"` | KISS link CRC (`tcp`/`serial`): host↔TNC integrity check. `rmnc` = RMNC/FlexNet CRC, `smack` = SMACK (CRC-16/ARC). Leave `none` for a plain KISS TNC/soundmodem. Upper or lower case does not matter. A `tcp`/`serial` port with any other value is left out, with a warning in the log. |
| `peers` | `[transport]` | list of `"host:port"` | `[]` | `axudp`/`axip`: peers to transmit to and accept datagrams from (`axudp` authenticates source IP:port, `axip` source IP — its port is ignored). |
| `peer_refresh` | `[transport]`, `[[port]]` | integer (s) | `300` | `axudp`: how often peers given by **name** are looked up again (§5.4). |
| `dest`, `port`, `via` | `[[route]]` | callsign, port `id`, list of callsigns | —, —, `[]` | A static route (§7.3): `dest` (without an SSID: all SSIDs) is reached on `port`, optionally through the digipeaters `via`. |
| `channel` | `[transport]`, `[[port]]` | integer | `0` | The TNC's radio channel (§5.2.1). `tcp`/`serial` (KISS): 0–15; 0–7 with `crc = "smack"`, only 0 with `"rmnc"`. `6pack`: 0–7, the TNC's ring address. |
| `txd` | `[transport]`, `[[port]]` | integer | 25 | `6pack`: TX delay (10 ms units), sent with each packet and used as channel access's slot. Left out, it is 25 at every bit rate. A value you set, `0` included, is used as it is. FluxNet's choice, not a FlexNet 6PACK default (§5.4). |
| `id` | `[[port]]` | integer | its position (0, 1, 2, …) | The port's number: what `[[hostmode]] port`, the node, the FlexNet-API and the console use to name it. |
| `name` | `[[port]]` | string | none | A label for your own notes. FluxNet does not show or use it yet. |
| `paclen` | `[transport]`, `[[port]]` | integer | `256` | The most info bytes in one I-frame (AX.25 N1) on the links the node and FlexNet applications open on that port; longer data is split (other links split at 256). Lower it if a partner drops long frames. |
| `baud` | `[transport]`, `[[port]]` | integer | `nil` (6PACK: 1200, FluxNet's own default) | `6pack`: the radio's bit rate; sizes channel access's base wait (§5.6). The TNC does not report it. |
| `duplex` | `[[port]]` | boolean | `false` | KISS serial / `6pack` / `as296`: FlexNet's duplex port mode — no carrier sense, short backoff (§5.6). Same as `d` in `port_mode`. |
| `port_mode` | `[[port]]` | letters | `""` | FlexNet's port mode letters (`x`, `-`, `s`, `u`, `d`, `c`, …), §5.6.1. |
| `channel_access` | `[[port]]` | `"flexnet"` / `"none"` | `"flexnet"` (KISS serial) | `"none"` writes KISS-serial frames at once, without the post-burst wait (§5.6). |
| `mode`, `txd9600`, `txd4800`, `txd1200`, `pid`, `usb_serial`, `hid_path`, `executable`, `refuse_on_flexnet` | `[[port]]` (`type = "as296"`) | see §5.5 | `0`, `12`, `16`, `25`, `0x0296`, —, —, next to the release, `false` | The AS296 modem (§5.5). |
| `address`/`addresses`, `call`, `port`, `mtu`, `tun`, `executable` | `[ip]` | see §5.7 | —, mycall, `0`, `576` (1500 with `flexnet_identical`), `"fluxnet0"`, next to the release | IP over AX.25 (§5.7). |
| `enabled` | `[ip]` | boolean | `true` | `false` keeps an `[ip]` section in the file without starting IP over AX.25. |
| `host_routes` | `[ip]` | list of prefixes | `[]` | Windows: prefixes routed to the Wintun adapter (§5.7). Linux and macOS set routes at install. |
| `prefix`, `note` | `[[ip.learn]]`, `[[ip.routed]]` | string | both: 44.0.0.0/9 + 44.128.0.0/10 (`learn = []` / `routed = []`: none) | Where routes may be learned; what may be forwarded (§5.7). |
| `forwarding`, `deliver_from_permanent`, `icmp_rate`, `icmp_burst` | `[ip]` | bool / bool / per s / count | `false`, `false`, `1` (`0` = no limit; `0` with `flexnet_identical`), `3` | Forwarding radio to radio and its ICMP errors ([FD-15](decisions.md), §5.7). |
| `vc_all`, `vc_idle`, `vc_queue`, `vc_max`, `vc_accept` | `[ip]` | bool / s / s / count / bool | `false`, `180`, `59`, `100`, `true` | Connected-mode IP links, as FlexNet/32 (§5.7). |
| `vc_mode` | `[ip]` | `"tcp"` / `"all"` / `"all_but_udp"` | `"tcp"` | What a `vc` route carries over its link (`vc_all = true` means `"all"`; `"all_but_udp"` is the older FlexNet/32's rule) (§5.7). |
| `host_source_check` | `[ip]` | bool | `true` (`false` with `flexnet_identical`) | Only the host's own addresses go from the TUN onto the radio (§5.7). |
| `flexnet_identical` | `[ip]` | bool | `false` | FlexNet/32's own behaviour where FluxNet deviates on purpose ([FD-14](decisions.md)); read the warning in §5.7 first. |
| `vc_retry`, `vc_queue_max` | `[ip]` | s / count | `0`, `0` (off) | FluxNet additions: connect hold-off, per-destination queue cap (§5.7). |
| `dest`, `via`, `digis`, `port`, `mode`, `vj`, `kind` | `[[ip.route]]` | see §5.7 | `vj`: `false`; `kind`: `"permanent"` | IP routes: destination → AX.25 station (§5.7); `vj` compresses TCP toward it; `kind = "manual"` lets learning replace the route. |
| `vj_auto` | `[ip]` | bool | `false` | Compress toward a station once VJ from it has arrived, as FlexNet/32 always does (§5.7). |
| `port`, `tcp`, `pty`, `channels`, `mycall` | `[[hostmode]]` | see §6.5 | `0`, —, —, `10`, mycall | WA8DED host mode for TNC terminal programs such as TNT (§6.5). |
| `t1` | `[timing]` | integer (ms) | `3000` | Base retransmit/ack timer. |
| `t3` | `[timing]` | integer (ms) | `180000` | Idle keepalive timer (3 minutes). |
| `t1_max` | `[timing]` | integer (ms) | `30000` | Upper bound on the adaptive RTO. |
| `n2` | `[timing]` | integer | `4` | Retransmit attempts before the link drops; see "How long a silent station is tolerated" below. |

**How long a silent station is tolerated.** The retransmit timer follows the measured round trip,
so on an AXUDP or other fast link the retries come quickly. They do not make FluxNet give up
sooner: a link is held at least as long as `t1` and `n2` describe with the timer doubling each
time, which is 45 s as they come (3 + 6 + 12 + 24). A link to a neighbour node with `t1`, `n2`
and `t1_max` at their defaults is held 80 s, and a call to it lasts 53 s, about what a FlexNet
node does. If you change one of the three, routing links follow your values like any other link.
On a slow radio link the measured timer is longer, and `n2` tries take longer than these bounds
anyway.

Unknown keys are ignored, so a stray typo won't stop the station — double-check spelling if a setting
seems not to take effect.

### 3.3 Where FluxNet stores its data

Machine-written state (for example the node's heard-stations list, or `ip-routes.json`: IP routes
changed while the station runs, §5.7) is saved atomically as JSON in a **data directory**:

- `$FLUXNET_DATA` if that environment variable is set, otherwise
- `~/.fluxnet` (your home directory).

The start scripts and services of the release bundles set `FLUXNET_DATA` themselves. On Windows:

| How FluxNet runs | Data directory |
|---|---|
| tray launcher or `start.bat`, folder writable (ZIP) | `data` next to `start.bat` |
| tray launcher or `start.bat`, installed under `C:\Program Files` | `%LOCALAPPDATA%\FluxNet\data` (`C:\Users\<you>\AppData\Local\FluxNet\data`) |
| Windows service (installer) | `data` in the install folder, `C:\Program Files\FluxNet\data` |

The service and the tray launcher therefore keep **separate** data, and so does each Windows user.
Nothing is copied when you switch from one to the other; to take the data along, stop FluxNet and
copy the files yourself.

> **Honest note about `data_dir`.** The `data_dir` TOML key is parsed into the configuration, but the
> store does **not** currently read it — the data directory is chosen only from `$FLUXNET_DATA` (else
> `~/.fluxnet`). To relocate stored state today, set the **`FLUXNET_DATA`** environment variable.

---

## 4. The interactive terminal (`mix flux.client`)

`mix flux.client` is FluxNet's console terminal — a modern *flextalk* / console-TNC. You give it your
callsign and the station to call, it opens the channel, and then you drive it with a handful of
slash-commands. Anything you type that does **not** begin with `/` is sent to the connected station.

### 4.1 Command-line flags

These are the exact flags the task accepts:

| Flag | Value | Default | Meaning |
|------|-------|---------|---------|
| `--config` | path | *(none)* | Load a TOML station config first (CLI flags still override it). |
| `--mycall` | callsign | `N0CALL` | Your callsign. |
| `--call` | callsign | *(none)* | The station you intend to connect to. |
| `--host` | host | `127.0.0.1` | KISS-over-TCP host (e.g. Direwolf). |
| `--port` | integer | `8001` | KISS-over-TCP port. |
| `--serial` | device | *(none)* | Use a serial TNC on this device. **Overrides `--host`/`--port`.** |
| `--speed` | integer | `9600` | Serial baud rate. |
| `--monitor` | *(flag)* | off | Print every heard frame while you work. |

### 4.2 In-session commands

Once running, type these (each also works by its first letter, and any unrecognised `/command` just
prints the help):

| Command | Aliases | What it does |
|---------|---------|--------------|
| `/connect` | `/c` | Establish the link to `--call`. (Nothing connects until you do this.) |
| `/disconnect` | `/d`, `/bye` | Release the link (stay in the terminal). |
| `/beacon TEXT` | `/b`, `/unproto TEXT`, `/u TEXT` | Send a connectionless **UI beacon**. Goes to your `--call` if set, otherwise to `BEACON`. |
| `/monitor` | `/m` | Reminder only — monitor is enabled at **startup** with `--monitor`, not toggled here. |
| `/help` | `/h`, `?` | Show the command list. |
| `/quit` | `/q`, `/exit` | Disconnect and leave (prints `73!`). |

Anything else you type is sent to the connected station (FluxNet appends the conventional carriage
return for you).

### 4.3 A worked session

Starting the terminal against Direwolf, with monitor on:

```console
$ mix flux.client --mycall N0CALL-1 --call DB0ABC --host 127.0.0.1 --port 8001 --monitor
FluxNet terminal — N0CALL-1 → DB0ABC via 127.0.0.1:8001
Type /connect to call, /help for commands, /quit to exit.
```

Now call the station, chat, send a beacon, and leave:

```text
/connect
*** Connected to DB0ABC
Hello DB0ABC, de N0CALL-1
...(their reply prints here as it arrives)...
/beacon Testing FluxNet de N0CALL-1
*** UI beacon sent to DB0ABC: "Testing FluxNet de N0CALL-1"
/quit
73!
```

With `--monitor` on, heard frames print alongside your QSO in this shape:

```text
MON DB0ABC>N0CALL-1 [i] "Good evening, de DB0ABC\r"
MON N0CALL-1>DB0ABC [rr]
```

The `MON src>dst [type]` line shows the source, destination and frame type; for I-frames and UI
frames the payload is appended.

---

## 5. Connecting to a radio

FluxNet reaches the air through a **KISS** channel. It supports two transports today, plus a
radio-less loopback for trying things out.

### 5.1 KISS over TCP (Direwolf, soundmodems, UZ7HO)

The default. Point FluxNet at your soundmodem's KISS-over-TCP port (Direwolf's default is **8001**):

```console
$ mix flux.client --mycall N0CALL-1 --call DB0ABC --host 127.0.0.1 --port 8001
```

Or in TOML:

```toml
[transport]
type = "tcp"
host = "127.0.0.1"
port = 8001
```

For the always-on daemon this transport **auto-reconnects**, so the station rides out the soundmodem
restarting. A TNC that keeps the connection open but takes no more data for 3 s counts as lost too:
FluxNet drops the connection, with a warning in the log, and connects again. Frames waiting to be
sent are dropped.

### 5.2 KISS over serial (a hardware TNC)

For a hardware TNC on a serial port, give `--serial` (which overrides `--host`/`--port`) and optionally
`--speed`:

```console
$ mix flux.client --mycall N0CALL-1 --call DB0ABC --serial /dev/ttyUSB0 --speed 9600
```

Typical device names: `/dev/ttyUSB0` or `/dev/ttyACM0` (Linux), `/dev/tty.usbserial-XXXX` (macOS),
`COM3` (Windows). In TOML:

```toml
[transport]
type   = "serial"
serial = "/dev/ttyUSB0"
speed  = 9600
```

> **Honest note.** The serial data path shares the same code as the TCP transport and passes the test
> suite. Physical KISS TNC interoperability still needs confirmation. Please
> report your observations.

With KISS and 6PACK, input with no frame end within 16 KiB (noise, a wrong speed, a device that is
no TNC) is dropped, with a warning in the log. Reception goes on with the next frame.

### 5.2.1 A TNC with several radios

Some TNCs and soundmodems serve two or more radios over one serial line or one TCP connection. KISS
and 6PACK number them: **channel** 0, 1, 2 and so on. Give each radio its own `[[port]]`, with the
same `serial` (or the same `host` and `port`) and its own `channel`:

```toml
mycall = "N0CALL-1"

[[port]]                    # port 0: the first radio
type    = "serial"
serial  = "/dev/ttyUSB0"
channel = 0

[[port]]                    # port 1: the second radio of the same TNC
type    = "serial"
serial  = "/dev/ttyUSB0"
channel = 1
```

FluxNet opens the device (or connects) once and shares it. Each entry is a full port: it receives
only its own channel, and everything it sends, every answer included, goes out on that channel.
`digipeat`, `neighbors`, `port_mode`, channel access, `txd` and (6PACK) `baud` are set per port.

- `channel` defaults to 0, so a TNC with one radio needs no change.
- With `crc = "smack"` KISS has channels 0–7 only. With `crc = "rmnc"` (or `port_mode` `c`) it is
  channel 0 only: the checksum mark uses the same byte as the channel.
- The ports of one TNC must agree in `type`, `speed` and `crc`, and each needs its own channel. An
  entry that does not, or whose channel is out of range, is left out with a warning in the log, and
  the station runs with the others. The first entry's settings are the ones used: if the first is the
  wrong one, correct it (the warning names both entries and the setting).
- Frames on a channel that no port uses are ignored; the log says so once per channel.
- Ports belong to one TNC when their `serial` names open the same device: on Linux and macOS
  `ttyUSB0` and `/dev/ttyUSB0` are one, on Windows `COM3` and `com3`. A symbolic link and its target
  count as one only if the TNC is plugged in when the station starts.
- `localhost` and `127.0.0.1` are one host. Write any other host the same way in both entries: a
  name and its IP address count as two hosts, so FluxNet would connect twice.
- With 6PACK, FluxNet assigns the TNC's address once for the line.

> Tested with simulated TNCs only. It has **not** been confirmed on a TNC with several radios.

### 5.3 Try it with no radio — Direwolf + BlackHole loopback

You can run a complete connected-mode QSO with **no radio and no antenna** by looping Direwolf's
transmit audio straight back into its own receiver through a virtual audio device. The ready-made
setup lives in **[`integration/direwolf/`](../integration/direwolf/)**.

```
FluxNet ──KISS/TCP──▶ Direwolf ──1200 AFSK──▶ BlackHole ──▶ Direwolf ──KISS/TCP──▶ FluxNet
 (L2 gen_statem)       (modulator)          (loopback)     (demodulator)      (L2 gen_statem)
```

On macOS:

```console
$ brew install direwolf
$ brew install blackhole-2ch          # virtual audio loopback device
```

Then, from the `integration/direwolf/` directory, start Direwolf with the provided config:

```console
$ direwolf -t 0 -c direwolf.conf
...
Ready to accept KISS TCP client application 0 on port 8001 ...
```

And, from the umbrella root, run the QSO driver:

```console
$ mix run integration/direwolf/qso_loopback.exs
```

You should see two stations (`TEST-1`, `TEST-2`) connect, exchange a line of text, and disconnect —
each frame genuinely modulated to 1200-baud AFSK and demodulated back:

```text
=== 1. Connect  TEST-1 -> TEST-2  (over Direwolf 1200 AFSK / BlackHole) ===
    RF   TEST-1>TEST-2 [sabm]
    L2   :connected
    ...
# RESULT: PASS — full connected-mode QSO over Direwolf
```

Two important details are baked into the supplied `direwolf.conf`:

- **`FULLDUP ON` is required** — on a single-instance loopback the receiver must run while
  transmitting, or Direwolf never hears its own audio.
- The device name **`"BlackHole 2ch"` contains a space and must be quoted** in `ADEVICE`.

(On Linux, use an `snd-aloop` ALSA loopback and set `ADEVICE plughw:Loopback,...`.)

### 5.4 AXUDP and 6PACK

Besides KISS, FluxNet speaks two more "port" transports that carry AX.25 onto a medium. Both are
selected in the **station config** (they are used by the daemon, `mix flux.station` — see §6; the
interactive `mix flux.client` currently opens KISS transports only).

**AXUDP — AX.25 over UDP/IP.** This is the internet-linked packet path: each AX.25 frame travels as a
UDP datagram (with the CRC-16/X-25 FCS appended), interoperating with other AXUDP/axip peers and
Direwolf's AXUDP mode. Datagrams are accepted only from a configured peer (authenticated by source
IP and port).

```toml
mycall = "N0CALL-1"
[transport]
type  = "axudp"
port  = 10093               # local UDP bind (93 is the AXUDP port, but privileged)
peers = ["44.0.0.1:93", "gw.example.net:10093"]
```

A peer given by **name** (dynamic DNS) is looked up again every `peer_refresh` seconds (default 300),
in the background, and sending and accepting follow the current address. If a lookup fails, the last
address stays in use. If a name cannot be resolved when the station starts, the port starts anyway and
the name is tried again every 30 seconds; nothing is sent to or accepted from that peer until then.
The log reports changes only. Peers given as IP addresses are used as they are.

**AXIP — AX.25 over raw IP.** The older internet-link encapsulation: the same payload as AXUDP but
carried directly in IP datagrams (**IP protocol 93**, no UDP header), so peers are plain IPs (no
port).

```toml
mycall = "N0CALL-1"
[transport]
type  = "axip"
peers = ["44.0.0.1", "44.0.0.2"]     # source-IP authenticated; ports N/A
```

The raw socket needs `CAP_NET_RAW`/root — but **FluxNet does not run the core as root for it**.
Instead a tiny privileged helper, `flux_rawfd`, opens the socket and hands the file descriptor to the
unprivileged core (over a Unix socket, via `SCM_RIGHTS`) and exits. You build it once and grant *only
that binary* the privilege:

```console
$ mix flux.rawfd                                     # builds → apps/flux_channel/priv/flux_rawfd
$ sudo setcap cap_net_raw+ep .../priv/flux_rawfd     # Linux
# macOS/BSD: sudo chown root .../flux_rawfd && sudo chmod u+s .../flux_rawfd
```

A downloaded bundle already carries `flux_rawfd` next to `fluxnet/`; grant the privilege to that
file (§2.4). `FLUXNET_RAWFD` names a helper elsewhere.

Then run the station normally (unprivileged). If you happen to already run privileged, you can skip the
helper by starting the channel with `socket_source: :direct` (opens the raw socket in-process).

> **Windows: use AXUDP, not AXIP.** Raw-IP AXIP (protocol 93) is a **Unix-only** transport here — the
> `flux_rawfd` helper relies on `CAP_NET_RAW`/setuid and `SCM_RIGHTS` file-descriptor passing, and
> Windows restricts raw protocol sockets outright. The Windows bundle therefore ships **no**
> `flux_rawfd`, and `type = "axip"` will not come up there. This costs you nothing in practice:
> **FlexNet/32 on Windows itself carries AX.25 over UDP** — its `axip.dll` is AXUDP on UDP/93, *not*
> raw proto-93 — so **AXUDP** (above) is the correct transport to reach FlexNet/32 and other
> internet-linked stations from Windows anyway. Raw AXIP only matters for proto-93 peers of the
> Unix/DOS lineage.

**6PACK — over serial to a 6PACK TNC.** A serial host↔TNC protocol, an alternative to KISS, in which
the host keeps real-time channel access (DCD/PTT are signalled continuously) and the TNC just does the
HDLC/modem work. FluxNet packs each frame into a 6PACK channel-data packet (6-bit packing + additive
checksum) and emits the PTT/priority byte; on receive it verifies the checksum and routes the frame.

A freshly powered TNC has **no address** and does not transmit frames sent to it. FluxNet therefore
sends the auto-config byte `0xE8` as soon as the port is open and then once a second for as long as
it stays open (a TNC may be power-cycled at any time). The TNC takes its address from it and passes
on `0xE8 | n`; with one TNC the answer is `0xE9`. FluxNet logs once when the TNC answers (with the
number of TNCs on the ring) and warns when there has been no answer for about 4 s. Until the TNC
has an address, everything it receives arrives with a checksum that is off by exactly 8; FluxNet does
**not** accept such frames. Frames it cannot decode are counted per reason and logged as a warning at
most once a minute (for that case with the hint that the TNC has probably not been assigned an address).

A serial device that is missing at start, or unplugged while running, does not stop the station: the
port stays "down" (frames for it are dropped), FluxNet retries every 5 s and logs only the changes.
The 6PACK address assignment starts again after a reconnect. A device name that is a symlink (for
example `/dev/serial/by-id/usb-...`) is resolved on every attempt; the serial driver itself accepts
names of at most 63 characters, so an unresolved long name cannot be used. This applies to KISS
serial too.

```toml
mycall = "N0CALL-1"
[transport]
type    = "6pack"
serial  = "/dev/ttyUSB0"
speed   = 9600
channel = 0                 # TNC/ring address 0–7 (several radios: §5.2.1)
baud    = 1200              # the radio's bit rate (channel access)
# txd   = 25                # TX delay, 10 ms units; leave out for 25
```

**TX delay.** `txd` is the time between keying the transmitter and the data, in 10 ms units. It is
also the slot of channel access (§5.6). **If you leave it out, it is 25 (250 ms), at every `baud`.**

This is FluxNet's choice, not a FlexNet 6PACK default. It rests on one report from a real radio at
9600 bit/s, where `txd = 10` was too short for the receiver and 25 worked; where the limit lies is
not known. A value you set is used as it is, `0` included. With `0` the data starts about 14 ms after
PTT (measured with one TNC firmware): a receiver that needs 10 to 30 ms to settle then loses short
frames, and channel access has no random backoff. Earlier versions of this manual showed `txd = 0`
in the example above; if you copied it, remove the line. Set your own value if your radio needs more
time, or if you know that it manages with less.

> **Honest scope.** AXUDP is tested over real UDP sockets (two stations complete a QSO on localhost).
> AXIP's packet pipeline (IP-header stripping, source-IP auth, FCS, routing) is tested with synthetic
> datagrams, and the `flux_rawfd` fd-passing handoff is tested end-to-end against the real helper in
> its `--udp` mode; the privileged raw socket itself isn't exercised in CI (it needs root); IPv4 only.
> The 6PACK codec is golden-vector tested and round-trips through its deframer, but has **not yet been
> driven by physical 6PACK hardware**; the address assignment above was added after a first test on a
> real TNC failed without it and has not yet been confirmed on one. FluxNet reads the TNC's DCD and
> RX announcements for channel access (§5.6); LEDs, calibration and the TNC watchdog are not modelled.

### 5.5 The AATiS AS296 USB modem (and the AS607)

The **AS296** is an AATiS self-build USB modem (9k6 and 4k8 FSK, 1k2 AFSK, POCSAG receive) that
FlexNet/32 drives with `as296.dll`. FluxNet drives it with the **`flux_as296`** sidecar, which the
station spawns for an `as296` port. The sidecar talks to the modem through the operating system's HID
API, so it needs no kernel driver and no WinUSB/Zadig swap. It ships in the bundles and the Windows
installer next to `fluxnet/`.

```toml
mycall = "N0CALL-1"
[[port]]
type    = "as296"
mode    = 0            # see the table below
txd9600 = 12           # TX delays in 10 ms units, as296.dll's defaults
txd4800 = 16
txd1200 = 25
# pid = 0x0607                  # an AS607 (untested)
# usb_serial = "..."            # or hid_path = "/dev/hidraw2": pick one of several modems
# executable = "/opt/fluxnet/flux_as296"   # default: next to the release, or $FLUXNET_AS296
# refuse_on_flexnet = true      # Windows: do not open while an original FlexNet kernel runs
# duplex = true                 # skip carrier sense (FlexNet's duplex port mode)
```

| `mode` | as296.dll name | TX / RX | TX delay used |
|---|---|---|---|
| 0 (`"9696"`) | TX/RX 9k6 (default) | 9600 / 9600 | `txd9600` |
| 1 (`"9612"`) | TX 9k6 / RX 1k2 | 9600 / 1200 | `txd9600` |
| 2 (`"1296"`) | TX 1k2 / RX 9k6 | 1200 / 9600 | `txd1200` |
| 3 (`"1212"`) | TX/RX 1k2 | 1200 / 1200 | `txd1200` |
| 4 (`"4848"`) | TX/RX 4k8 (CPU 1.0b and later) | 4800 / 4800 | `txd4800` |
| 5 (`"pocs"`) | RX POCSAG 1k2: **receive only** | — | — |
| 6 (`"poci"`) | RX POCSAG inverted: **receive only** | — | — |

`mix flux.import_flexnet` (and the installer's "Import my FlexNet config") turns an `as296.dll`
channel into this block, carrying `Mode` and the three TX delays over 1:1.

**Channel access.** As with FlexNet, the station decides when to transmit (see §5.6). The modem
reports DCD and PTT in its status reports, and FluxNet holds TX while another station's carrier is
up. The web console's channel table shows the modem's state (up/down, firmware version byte,
DCD/PTT/not ready, queued frames).

**Linux: allow access to the modem.** The modem appears as a `/dev/hidraw*` node, which only root
may open by default. As root, create `/etc/udev/rules.d/60-aatis-as296.rules` containing:

```
# AATiS AS296 / AS607 USB packet modems (FluxNet flux_as296)
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="7355", ATTRS{idProduct}=="0296", MODE="0660", GROUP="plugdev", TAG+="uaccess"
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="7355", ATTRS{idProduct}=="0607", MODE="0660", GROUP="plugdev", TAG+="uaccess"
```

Then run `sudo udevadm control --reload-rules && sudo udevadm trigger` and re-plug the modem.
`uaccess` lets the logged-in desktop user in; for a service account, put it in the `plugdev` group
(the group name varies by distribution). Unlike the GPL Linux driver `usb-as296-to-tty-d`, FluxNet
does not detach the kernel's HID driver and needs no `kissattach`.

**Windows: not at the same time as FlexNet.** FlexNet's `as296.dll` and `flux_as296` both use
Windows' HID driver and could both open the modem at once. They would then corrupt each other's
traffic and settings. Stop FlexNet before starting a FluxNet AS296 port. If an original FlexNet kernel
is running (and this station runs no FlexNet-API shim of its own), FluxNet logs a warning; with
`refuse_on_flexnet = true` it does not open the modem at all.

**macOS:** the modem is opened exclusively; no setup is needed.

> **Hardware scope.** A field report confirms receive, transmit and digipeating with an AS296
> at 9600 bit/s. Automated tests run a full QSO through the sidecar against a loopback fake.
> Status-report timing and bits, sustained USB throughput, POCSAG reception and the AS607
> still need hardware verification.

### 5.6 Channel access: when a port transmits

FlexNet's kernel, not the TNC, decides when its 6PACK and AS296 ports transmit. FluxNet now does the
same, with the same model, for **6PACK**, **AS296** and **KISS over serial**:
- **Carrier sense.** While the modem reports DCD from another station (or a 6PACK TNC announces a
  received frame), frames wait in the port's queue. KISS reports no DCD, so a KISS port never waits
  for a carrier.
- **Backoff.** After each of its own bursts, a half-duplex port waits **slot × (1–4, random) + base**.
  - The slot is the port's TX delay (6PACK: `txd`, 25 if not set, §5.4).
  - The base is `scale × 6 + 1000` ms (at most 2550 ms, about 1.4 s at 9600 Bd), once a station
    has been heard on the port.
  - While the channel is busy, the wait is the slot × (stations heard − 1).
  - A duplex port (`duplex = true`) skips carrier sense and backs off `slot × 2 + 100` ms.
- **No KISS parameter frames.** FluxNet sends no TXDELAY/P/SlotTime to a KISS TNC, as FlexNet does
  not. Whether a KISS TNC also does carrier sense with its own stored settings depends on its
  firmware. The KISS specification says it should; that is unverified for real TNCs.
- `channel_access = "none"` on a `[[port]]` turns this off for KISS serial (each frame is written at
  once, as before). KISS over TCP (Direwolf and other soundmodems) does not use it.

For 6PACK, also set `baud` to the radio's bit rate: it sizes the base wait. The TNC does not report
its rate, so this setting is the only source, as in FlexNet (its channel's `Baudrates` value; the
importer carries it over). The default 1200 is FluxNet's own: FlexNet has none and disables a 6PACK
channel without a rate, and the importer skips such a channel.

---

### 5.6.1 Port mode letters (`port_mode`)

Each port carries FlexNet's mode word, written as letters in FlexNet's order `x y a s m u c p|d t r
z` (the web console shows them in the channel table; FlexNet applications read and set them with
`get_chmode` / `set_chmode`):
```toml
[[port]]
type      = "serial"
serial    = "/dev/ttyUSB0"
port_mode = "su"                # a shared transmitter, and no DAMA master accepted
```
| Letter | Effect in FluxNet |
|---|---|
| `x` | **TX off, RX on.** Frames are reported as sent but nothing goes on air; receiving, the links and the API keep working. Clearing it restores TX at once. Every transport. |
| `-` (or `---`) | **Port off.** Sending is refused and received frames are dropped. Every transport. Shown as `---`. |
| `s` | **Shared transmitter.** Only one `s` port transmits at a time: each gets a 1 s turn in round-robin order when no `s` port is busy; the others wait (their frames stay queued). A single `s` port is free 0.9 s of every 1.1 s, as in FlexNet. Ports with channel access (KISS serial, 6PACK, AS296). |
| `u` | **Refuse a DAMA master.** When a connected station polls as a DAMA master, FluxNet sends it `DAMA master not allowed` and disconnects; your application only sees the disconnect. Without `u` (and without `m`) the port becomes a DAMA slave instead (below). With `m` as well: a station that polls more than twice without an answer from us gets `*** too many polls` and is disconnected. |
| `d` | Full duplex (channel access, §5.6). `duplex = true` sets it too. |
| `c` | KISS with the RMNC CRC. `crc = "rmnc"` sets it too. |
| `m` | **DAMA master** (below). |
| `y` | In a node using port SSIDs, allow direct user traffic on an input with no SSID. Port permissions still apply. |
| `a` | With node port SSIDs, announce this node and discover routing neighbours. **Can transmit and start connections without a user command.** See §7.4. |
| `p`, `t`, `r`, `z` | Stored and shown; no effect in FluxNet (a warning says so). `p` is shown instead of `d` when both are set. |

Unknown letters are ignored with a warning.

**DAMA master (`m`).** The port polls its connected stations in turn, as FlexNet/32 does
(measured on both FlexNet/32 builds; [FD-20](decisions.md)). `m` can also be set while the
station runs.
- Every frame the port sends is DAMA-marked (bit `0x20` of the source SSID octet cleared).
  Frames it digipeats pass unchanged.
- A station gets data only when it is polled, or at once after it sent the master an I-frame.
  A burst is at most the link's window minus what is still unacknowledged, with P on its last
  frame; the window starts at 2 and grows by 1, up to 7, each time everything outstanding is
  acknowledged. A station with nothing to receive gets RR with P.
- A newly connected station is polled at once (0.2 s after its UA). A station with fresh data is
  polled about every 0.8 s; as its credit runs down the interval
  grows in steps to 1.4, 2.0, 2.6 and finally 3.2 s for an idle station. An answer with F
  restarts the scheduler's pass; it does not bring the next poll forward. A poll the station did
  not answer puts the next one 0.5 s later (3.7 s idle).
- Beacons (UI) leave just after the next poll. Answers to a station's own polls leave at once.
- A station that stops answering is dropped about 90 s after the first unanswered poll, without
  DISC or DM (T1 = 900 ticks of 100 ms, plus scale / 16 × 128).
- Stations without DAMA support are polled the same way.
- With `u` as well, a station polling more than twice without an answer would get `*** too many
  polls`; as answers leave at once this does not happen (the original showed it neither).

**DAMA slave (any port without `m` and `u`).** When a connected station sends DAMA-marked frames
(it is a DAMA master), its link becomes a slave link:
- While a port has slave links the whole port transmits only when the master polls (a marked
  frame with P). The opening lasts until the transmission counts as over, 100 ms after its
  first frame on ports without PTT feedback: the answer to the poll, what was held, the I-frames
  the slave links have ready (they use the same adaptive window).
- After the last slave link the port stays blocked about 2 s (10 ticks and a final 1 s block).
- T1 on slave links is long (as above); FluxNet does not poll the master on its own.
- A lost frame does not wait for it: a poll that does not acknowledge everything makes the
  slave link send the oldest missing frame again behind its answer, one per poll until all are
  through.
- A connect started while the port is a slave goes out without P, inside the master's next poll.
  The first connect to a master goes out normally, with P.
- Disconnecting a slave link sends no DISC: the link is dropped at once, and the master's later
  polls to it are answered with DM (F). This is what the original usually did; why is not
  established, so it is marked provisional.

On KISS serial, 6PACK and AS296 ports a master's poll and a slave's answer go out at once,
without channel access's backoff; other frames keep it. The master's scheduler stands still
while the channel is busy (DCD, PTT, receiving). The times that depend on the modem speed use the
port's channel-access scale, halved only on a port configured duplex (`d`); on AXUDP, AXIP and
KISS over TCP it is 0. One detail is FluxNet's reading until it is measured: digipeated frames
are not marked.

### 5.7 IP over AX.25 (TCP/IP over the radio)

FluxNet can carry your computer's IPv4 traffic over AX.25, the way FlexNet/32's IP coupler does:
IP datagrams go out as AX.25 frames with PID `0xCC` (RFC 1226), and AX.25 ARP (PID `0xCD`) is
answered. Your computer sees an ordinary network interface (a TUN device); the station moves the
datagrams between it and the radio ports.

> **This release:** Linux (a persistent TUN device), macOS (a `utun` from a setuid helper) and
> Windows (a Wintun adapter, in the Windows service only); datagram (UI) and connected (VC) mode;
> forwarding between radio stations (off by default).

**What it does**
- **To the radio:** the route table picks the station that fronts the destination (callsign,
  digipeaters, port). Datagrams over 256 bytes are fragmented per RFC 791 into pieces of at most
  256 bytes, as FlexNet/32 does. A datagram with Don't-Fragment set that is too big is dropped,
  and your computer gets ICMP "fragmentation needed" (3/4, next-hop MTU 256). That ICMP message
  carries the unreachable destination as its source address (your computer would discard one that
  claims its own address). Most systems will not go below a path MTU of 552–576 and then send
  without Don't-Fragment, so FluxNet fragments those datagrams.
- **The host's MTU is 576**, the smallest MTU every IP host must accept (RFC 791), set on the
  TUN device (Linux), in the helper's file (macOS) or on the adapter (Windows, which refuses
  anything smaller). A TCP segment then carries up to 536 bytes, and FluxNet cuts larger
  datagrams for the radio: RFC 791 fragments of at most 256 bytes on a UI route, PID `0x08`
  segments on a link. 256 would mean 216-byte TCP segments (too small to be efficient) and is
  refused by Windows; FlexNet/32 itself presents an MTU of 1500 (`flexnet_identical`,
  [FD-14](decisions.md)).
- **From the radio:** UI frames to the IP callsign or to `QST` carrying IP or ARP are used, as
  FlexNet/32 does (anything else is ignored); IP datagrams are checked, and those for your
  computer's address go to the TUN (fragments as they are: your computer reassembles them).
  Others are forwarded (when forwarding is on, see below) or dropped.
- **Learning:** a datagram received from a station teaches "this source IP is reached via that
  callsign", as FlexNet/32 does, but only inside the **learn table** below. A route you configured
  is **permanent** by default (FlexNet/32's permanent entries): it always wins over a learned one
  and is never overwritten. With `kind = "manual"` it is only a starting point (FlexNet/32's manual
  entries): what the station learns from received traffic replaces it, as it updates a learned
  route.
  Learned routes do not age, as in FlexNet/32; FluxNet keeps at most 1000 of them and drops the
  least recently used beyond that (a FluxNet safety limit).
- **ARP:** requests for your computer's address (sent to the IP callsign or to `QST`) are answered;
  requests for other addresses are not. The reply's sender address is written as FlexNet/32 writes
  it (SSID byte `(ssid << 1) | 1`); its target address is the requester's callsign, where
  FlexNet/32 leaves whatever was in its buffer (with `flexnet_identical`: zeros). FluxNet never
  reads that field in replies it receives. FluxNet sends no ARP requests in this release (neither
  does FlexNet).
- **Frames with more than 300 info bytes** are dropped silently, as FlexNet/32 drops them (no
  reply, no ICMP): a datagram over 300 bytes has to arrive fragmented.
- **Only your computer's own addresses go on air** (`host_source_check = true`, the default):
  datagrams from the TUN with another source address (another interface of your computer) are
  dropped and counted. FlexNet/32 sends any source; `flexnet_identical` does too.
- **Connected mode** (a route with `mode = "vc"`): **TCP** to that destination goes over an AX.25
  link to the route's station instead of UI frames; other protocols still go UI unless you set
  `vc_all = true`. FlexNet/32 makes the same split, and only such datagrams open a link. (Older
  FlexNet/32 versions sent everything except UDP over links.) A datagram over 256 bytes is not
  fragmented on a link: it is cut into PID `0x08` segments (the scheme FlexNet/32 uses, equal-sized
  pieces) and put back together at the other end. Van Jacobson compressed TCP/IP (RFC 1144, PIDs
  `0x06`/`0x07`) from a peer is always decompressed. FluxNet compresses TCP toward a station only
  when you ask for it, using FlexNet/32's rule: the route to that station has `vj = true`, or
  (with `[ip] vj_auto = true`) VJ from that station has already been received. Whether a link
  compresses is fixed when the link is made, as in FlexNet/32: a route changed later affects only
  the next link. FlexNet/32 itself
  always does the second; FluxNet leaves it off by default. The compressor itself follows
  FlexNet/32's rules (slot handling, which header changes force an uncompressed packet, when the
  connection number is sent). FlexNet/32's suppression of TCP retransmissions on links is
  available only with `flexnet_identical` (below). A FlexNet/32 peer likewise compresses
  toward you only if its route to you enables VJ, or after it has received VJ from you.
- **IP links** behave as FlexNet/32's do:
  - A link opens when the first datagram for it arrives and is shared by all destinations behind
    that station (the full callsign with SSID). There are at most `vc_max` (100) links; beyond
    that no new link opens (datagrams wait) and incoming connects are refused with DM.
  - Datagrams waiting for a link are queued **per destination route** and age out after
    `vc_queue` (59) seconds. A retransmitted TCP segment goes to the back of the queue and its
    older copy is dropped (same IP header shape, length and source; same ports, sequence number
    and flags, PSH aside; never when URG is set).
  - The gateway services everything in one pass, on every event and at least every 50 ms. A
    failed connect is tried again on the next pass for as long as datagrams are queued, and given
    up when they have aged out. FluxNet paces those attempts to at most one per T1 (3 s by
    default), so a station that answers with DM is not flooded with connects; only one attempt
    runs at a time. FlexNet/32 tries again on the very next pass; `flexnet_identical = true`
    restores that ([FD-14](decisions.md)).
  - A link closes after `vc_idle` (180) seconds with no I-frame received and nothing sent; that
    disconnect discards anything still unsent. The 4th I-frame in a row whose PID is not IP, ARP,
    VJ or a segment closes it the same way (an empty or oversized I-frame is not counted).
  - Incoming links are accepted on the IP callsign only (`vc_accept`), and a datagram received
    over a link teaches its source as a `vc` route over that link. If the IP callsign falls
    inside the node's SSID range, the node answers those connects instead; give IP its own SSID.
  - FluxNet additions, off by default: `vc_retry` (seconds to wait between connect attempts to
    the same station) and `vc_queue_max` (datagrams per destination queue).
- **IPv6** is not carried (AX.25 has no PID for it): it is dropped and counted.

**Linux: set up the TUN device (once, as root).** The station runs without root: it attaches to a
persistent TUN device that belongs to the station's user. Address, MTU and routes are set here,
because changing them needs privileges.
```sh
ip tuntap add dev fluxnet0 mode tun user fluxnet      # owned by the user that runs FluxNet
ip addr add 44.130.63.47/32 dev fluxnet0               # your AMPRNet address
ip link set fluxnet0 mtu 576 up                        # = [ip] mtu (the RFC 791 minimum)
ip route add 44.130.0.0/16 dev fluxnet0                # what goes over the radio
sysctl -w net.ipv6.conf.fluxnet0.disable_ipv6=1
```
Route only the AMPRNet prefixes you reach by radio. **Never route all of 44.0.0.0/8 there:**
44.192.0.0/10 is no longer AMPRNet (it was sold in 2019) and is ordinary Internet space now.
To keep the device across reboots, use your distribution's network configuration (for example a
systemd-networkd `.netdev` with `[Tun] User=fluxnet`, plus a `.network` file).

**macOS: install the helper (once, as root).** macOS creates a `utun` device only for root, so the
bundle carries a small helper, `flux_tun_helper`, that creates it, sets its address, MTU and routes,
hands it to the station and exits. The station itself runs as your user. The helper reads its
settings only from `/etc/fluxnet/tun.conf`, which must belong to root and be writable by root only,
so whoever may run it cannot route anything else into the device:
```sh
cd /path/to/the/bundle
sudo chown root:staff flux_tun_helper && sudo chmod 4750 flux_tun_helper   # staff: your user's group
sudo mkdir -p /etc/fluxnet
sudo tee /etc/fluxnet/tun.conf >/dev/null <<'CONF'
address = 44.130.63.47      # your AMPRNet address
mtu     = 576
route   = 44.130.0.0/16     # what goes over the radio; one line per prefix
CONF
```
The same rule as on Linux: never `route = 44.0.0.0/8`. On macOS `[ip] tun` is not used; the
device is named `utunN` by the system and is gone when the station stops. If you want a dedicated
group instead of `staff`, create one and put the station's user in it.

**Windows: the service creates a Wintun adapter.** Only the Windows service (it runs as SYSTEM)
may create network adapters, so IP over AX.25 works when FluxNet runs as the service, not when you
start it by hand as a normal user. The installer ships `wintun.dll` (by WireGuard LLC, licence in
`wintun-LICENSE.txt`). Name the adapter with `tun`, and list what goes over the radio in
`host_routes`; the adapter gets your `address` and these routes each time the station starts:
```toml
[ip]
address     = "44.130.63.47"
tun         = "FluxNet"
host_routes = ["44.130.0.0/16"]
```

**Configure the station**
```toml
[ip]
address = "44.130.63.47"        # your computer's address on the TUN (or addresses = [...])
call    = "N0CALL-10"           # the IP callsign (default: mycall); keep it apart from the node's SSIDs
port    = 0                     # default radio port
mtu     = 576                   # must match the TUN device's MTU (default 576)
tun     = "fluxnet0"
# executable = "/opt/fluxnet/flux_tun"   # default: next to the release
# connected mode (routes with mode = "vc"):
# vc_all    = false             # true: every protocol over the link, not only TCP
# vc_mode   = "tcp"             # or "all" (= vc_all), or "all_but_udp" (the older FlexNet/32)
# vc_idle   = 180               # s with no I-frame either way before an IP link is closed
# vc_queue  = 59                # s a datagram may wait for its link to come up
# vc_max    = 100               # IP links at most
# vc_accept = true              # accept incoming links to the IP callsign
# vc_retry  = 0                 # FluxNet: s between connect attempts to a station (0: every pass)
# vc_queue_max = 0              # FluxNet: datagrams per destination queue (0: no cap)
# vj_auto   = false             # compress toward a station once its VJ arrives (FlexNet/32 does)

[[ip.route]]
dest  = "44.130.20.78"          # an address, a prefix like "44.130.20.0/24", or "default"
via   = "DB0BM-8"               # the station that fronts it
digis = ["DB0TTM"]
port  = 0
mode  = "ui"                    # "ui" (datagram) or "vc" (connected: TCP over an AX.25 link)
# vj  = true                    # vc: VJ-compress TCP toward this station
# kind = "permanent"            # or "manual": learning from received traffic may replace it

[[ip.route]]
dest = "default"                # everything else, like FlexNet's 0.0.0.0 entry
via  = "DB0GW-10"
```

**The learn table** — where FluxNet may learn routes from received traffic. Without any
`[[ip.learn]]` entries the built-in defaults apply, the two AMPRNet blocks:
```toml
[[ip.learn]]
prefix = "44.0.0.0/9"
note   = "AMPRNet"

[[ip.learn]]
prefix = "44.128.0.0/10"
note   = "AMPRNet"
```
Add or remove entries as you like; once you list any, only your list counts. `learn = []` (inside
`[ip]`) means "learn nowhere".

**Forwarding (radio to radio)**, off by default. With `forwarding = true` the station passes on
datagrams it receives over the radio that are not for your computer, as FlexNet/32 does: the TTL
goes down by one (at 1 the datagram is dropped and the sender gets ICMP "time exceeded", 11/0),
the route table picks the next station (any port, UI or a link, with DF on a UI route answered by
ICMP 3/4), fragments are passed on as fragments, and VJ is undone on the way in and redone only if
the outgoing link uses it. FluxNet differs from FlexNet/32 in these points ([FD-15](decisions.md)):
- **Only destinations in the forwarding scope** (`[[ip.routed]]`) are forwarded. It has the same
  shape as the learn table and the same defaults, 44.0.0.0/9 and 44.128.0.0/10; `routed = []`
  forwards nowhere. FlexNet/32 forwards all of 44.0.0.0/8, which includes space that is no longer
  AMPRNet.
- **Never back to where it came from:** a datagram whose next hop is the station it arrived from
  (same port, same callsign) is dropped and the sender gets ICMP 3/1. FlexNet/32 sends it back and
  relies on the TTL (`flexnet_identical` does the same).
- **ICMP errors are rate-limited** per destination: `icmp_rate` per second (1), bursts of
  `icmp_burst` (3); `icmp_rate = 0` is no limit (the default with `flexnet_identical`). No error
  ever goes about a datagram from a zero, loopback, multicast or broadcast source or to a multicast
  or broadcast destination (except with `flexnet_identical`).
- **No silent black hole:** a datagram that has waited `vc_queue` (59) seconds without any route
  (not even a default) is dropped with ICMP 3/1 to its sender; FlexNet/32 drops it silently. A
  route learned in the meantime still takes it.
- **The permanent-sender hand-off** is its own option, `deliver_from_permanent = true` (off by
  default): a datagram that is not forwarded, from a sender covered by one of your permanent
  configured routes (not the default; manual routes do not count), goes to your computer. FlexNet/32 always does this, which makes your
  computer a gateway for those stations.

```toml
[ip]
forwarding = true
# deliver_from_permanent = false
# icmp_rate = 1
# icmp_burst = 3

[[ip.routed]]                   # the forwarding scope; without entries: 44.0.0.0/9 + 44.128.0.0/10
prefix = "44.130.0.0/16"
note   = "DL"
```
Counters on the console's IP page: `forwarded`, `ttl_expired`, `loop_dropped`, `unrouted_expired`,
`permanent_to_host`, `icmp_sent`, `icmp_limited`.

The web console's **IP** page (`/ip`) shows the gateway (IP callsign, host addresses, TUN
state), the route table (configured, changed at runtime and learned entries), the IP links and
the datagrams waiting for one, the learn and routed tables, the counters and the connected-mode
settings. The learn and routed tables are read-only there.

**Changing routes while the station runs.** On the IP page, the form under the route table adds a
route or changes the one for the same destination (`edit` fills it from a row). It has the
`[[ip.route]]` fields: `dest` (an address, a prefix, or `default`), `via`, the digipeaters
(separated by spaces), `port`, `mode` (`ui`/`vc`), `kind` (`permanent`/`manual`) and VJ. The
values are checked as in `station.toml`; an invalid route is refused with the reason. `delete`
removes a route of any kind, also a learned one. A datagram waiting for a route (up to
`vc_queue`, 59 s) goes out as soon as a matching route is saved. Programs can do the same
through `FluxChannel.IP.Gateway.put_route/2`, `delete_route/2` and `reset_routes/1`.

What happens on a restart: the changes are kept in the data directory (`ip-routes.json`, §3.3)
and applied over `station.toml`'s routes.
- A route added or changed at runtime replaces `station.toml`'s route for that destination,
  even if `station.toml` was edited since. The *From* column says `runtime`.
- A `station.toml` route deleted at runtime stays deleted.
- Destinations without a runtime change come from `station.toml`, so routes added to the file
  later appear on the next start.
- Learned routes are not kept.

**use station.toml** drops every runtime change at once; the configured routes are the file's
again, and learned routes stay. Deleting `ip-routes.json` while the station is stopped does the
same. ([FD-19](decisions.md))

**`flexnet_identical` (default off).** FluxNet deviates from FlexNet/32's IP over AX.25 in a few
deliberate points, for courtesy on the channel and for TCP's sake ([FD-14](decisions.md)).
`[ip] flexnet_identical = true` switches FlexNet/32's behaviour back on for all of them but one
(the last item):
- **Reconnects are not paced:** after a failed or refused connect, the next connect starts on the
  very next service pass while datagrams younger than 59 s wait for that station. A station that
  answers with DM gets a new connect after every round trip.
- **TCP retransmissions are suppressed on links.** Within 45 s of the last segment of a TCP
  connection passed on, a segment is dropped without being sent if its sequence number is lower
  than that segment's, or if it has the same flags, sequence number, acknowledgement number (with
  ACK) and urgent pointer (with URG) and is not longer. Counted as `tcp_dup_suppressed`.
- **MTU 1500, DF cleared:** the default `mtu` becomes 1500 (set the TUN device to match), and the
  host's datagrams that carry only Don't-Fragment lose it, so they are fragmented to 256 bytes on
  air instead of being refused with ICMP.
- **All IP options are copied into every fragment** (RFC 791 copies only some).
- **Forwarding as FlexNet/32 forwards** (when `forwarding` is on): no loop guard, no ICMP 3/1 for
  datagrams that waited 59 s without a route, ICMP errors not rate-limited (`icmp_rate` defaults to
  0) and sent about any source. The scope (`[[ip.routed]]`) and `deliver_from_permanent` stay as
  configured.
- **Not restored: the source address of ICMP errors to your computer.** FluxNet uses the
  offending datagram's destination. FlexNet/32 sends these from the station's own address, which
  your computer discards as a packet claiming its own address, so this stays FluxNet's way in
  both modes.

> **Warning: TCP suffers in this mode.** The retransmission drop also removes TCP's duplicate
> ACKs (fast retransmit stops working), its window updates and its own retransmissions while the
> 45 s window lasts, so a lost segment can stall a connection; and when a connection's sequence
> numbers wrap around 2³², every segment looks "lower" and the connection stalls for 45 s. Use it
> only when FluxNet must behave exactly like FlexNet/32, for example to compare the two side by
> side.

## 6. Running as an always-on service

For an unattended station — a digipeater, a node, or just a station you leave connected — run the
**daemon** (`flux_station`) instead of the terminal. It brings up a supervised, auto-reconnecting
channel and, optionally, a digipeater.

### 6.1 In development (foreground)

```console
$ mix flux.station --config station.toml
FluxNet station up: N0CALL-1 via 127.0.0.1:8001 (digipeat=false)
Ctrl-C to stop.
```

`mix flux.station` takes only `--config` (or the `FLUXNET_CONFIG` environment variable) — all other
settings come from the TOML file.

### 6.2 As a real service (build the release)

Use a downloaded bundle (§2.4) or build one with `dist/build.sh`, and put the bundle folder at
`/opt/fluxnet`, where the service templates expect it: the launcher is then
`/opt/fluxnet/fluxnet/bin/fluxnet`, the config `/opt/fluxnet/station.toml`, and the sidecars sit next
to `fluxnet/`. (A bare release from [§2.3](#23-build-a-release-for-a-permanent-station) goes to
`/opt/fluxnet/fluxnet`, the same layout.) The daemon finds its config and data via environment
variables:

| Variable | Meaning |
|----------|---------|
| `FLUXNET_CONFIG` | Path to your `station.toml`. **Required** for the daemon to start a station — without it the release boots idle and opens no channel. |
| `FLUXNET_DATA` | Data directory for persisted state (default `~/.fluxnet`). |

A quick foreground test of the release:

```console
$ /opt/fluxnet/start          # = FLUXNET_CONFIG=/opt/fluxnet/station.toml /opt/fluxnet/fluxnet/bin/fluxnet start
```

Then install it per platform (unit files and full steps are in **[`deploy/`](../deploy/)**):

- **Linux — systemd.** Create the account it runs as (`sudo useradd -r -s /usr/sbin/nologin
  fluxnet`), copy [`deploy/systemd/fluxnet.service`](../deploy/systemd/fluxnet.service) (the bundle's
  `service/fluxnet.service`) to `/etc/systemd/system/` (change its `/opt/fluxnet` paths if the bundle
  is elsewhere), then:

  ```console
  $ sudo systemctl enable --now fluxnet
  ```

  The unit sets `FLUXNET_CONFIG` and `FLUXNET_DATA` (`/var/lib/fluxnet`, created by systemd),
  restarts on failure, and stops gracefully on `SIGTERM`. Its log is in the journal
  (`journalctl -u fluxnet`).

- **macOS — launchd.** Make `/opt/fluxnet` yours (`sudo chown -R "$USER" /opt/fluxnet`), copy
  [`deploy/launchd/de.eligs.fluxnet.plist`](../deploy/launchd/de.eligs.fluxnet.plist) to
  `~/Library/LaunchAgents/` and `launchctl load` it. It runs as you at load, keeps the service alive,
  and keeps its data and log in `/opt/fluxnet` (`data/`, `fluxnet.log`, `fluxnet.err`).

- **Windows — erlsrv.** The installer's "Run as a Windows service" option does all of this. By
  hand, from an elevated Command Prompt in the release directory, register the service, hand it
  its config, and start it (`erlsrv.exe` is in `erts-<vsn>\bin`):

  ```bat
  bin\fluxnet.bat install
  erts-17.1\bin\erlsrv.exe set fluxnet_fluxnet -env "FLUXNET_CONFIG=C:\fluxnet\station.toml" -env "FLUXNET_DATA=C:\fluxnet\data" -workdir "C:\fluxnet\data" -stopaction "init:stop()."
  erts-17.1\bin\erlsrv.exe start fluxnet_fluxnet
  ```

  Then set how Windows starts it, as the installer does (the service name is in
  [`deploy/windows/README.md`](../deploy/windows/README.md)): delayed automatic start, because an
  ordinary automatic start fails on Windows 11, and three restarts if it fails.

  erlsrv knows the service as `fluxnet_fluxnet`, which is also its display name in the Services
  console. Its Windows service name is generated by erlsrv (e.g. `fluxnet01dd6d7cd4e3e3e0`, the
  display name's first part plus the creation time) and changes with each registration, so use
  `erlsrv stop|start|remove fluxnet_fluxnet`, or the display name
  (`Get-Service -DisplayName fluxnet_fluxnet`). `bin\fluxnet.bat` has no `remove`, and its `start` runs a separate
  foreground node, not the service. See [`deploy/windows/README.md`](../deploy/windows/README.md).

**A station that does not start** (a mistake in the config, a port already in use) writes why to
`last-error.txt` next to its config, or, where that folder is read-only, to
`%LOCALAPPDATA%\FluxNet\` (Windows). The Windows tray launcher shows the text; the Windows
service also writes it to the Application event log (source `FluxNet`).

**A failing extra does not stop the station.** The FlexNet API (`[flexapi]`), IP over AX.25,
host mode, the web console and an AS296 port's helper program are started again if they fail,
after 5 seconds at first and at most every 5 minutes, while the ports and the node keep running.
The first failure is logged and written to `last-error.txt` under the heading "FluxNet is
running, with a warning.", with the cause and what to do; the tray launcher shows it.

### 6.3 Running a digipeater

To have your always-on station repeat other stations' frames, set one key:

```toml
mycall   = "DB0XYZ-1"
digipeat = true

[transport]
type = "tcp"
host = "127.0.0.1"
port = 8001
```

With `digipeat = true` and a callsign set, the daemon starts a standalone digipeater on the channel.
It watches every heard frame and, whenever your station is the next un-repeated hop in a frame's path,
marks the "has-been-repeated" bit and re-sends it. Marking that bit is what naturally prevents loops.

**Without node port SSIDs**, with several ports (`digipeat = true` in more than one `[[port]]`), a frame can leave on another port
than the one it came in on. FluxNet looks at the **next station**, which is the next digipeater still to
be passed, else the destination. The frame changes port only if that station is reached **directly** on
another port — by a static route without `via`, or because it was heard there — and has **not** been
heard directly on the receiving port, **and both ports have `digipeat = true`**. In every other case it
is repeated on the receiving port, so beacons to `APRS`, `CQ` and the like stay where they are. The
routing table is not used here: a station known only from a neighbour, or behind the `via` of a static
route, would need a digipeater the frame does not name. A frame is sent on one port only, and its path is
not changed. This works without `[node]`; the stations heard are kept in memory, so after a restart a
station has to be heard again.

> **Provisional.** How FlexNet chooses the port in this case is not confirmed. The rule may change.

Frames that answer one of the node's onward connects (`TARGET > USER via NODE`) belong to that link and
are not digipeated as well. UI (unproto) frames are never held back.

**With a node and no port SSIDs** (`[node]`), the same port permissions apply when a connected-mode frame
names the **node call** as its next digipeater. The SSID must match. Enable digipeating
on both ports if a neighbour should be able to route a connect through your station.
UI frames still require the station call. If both calls match, the frame goes out once.

**With node port SSIDs.** Giving any `[[port]]` a `node_ssid` switches the whole
node to the routing rules below. The value must be an integer in the node's
`ssid_lo` to `ssid_hi` range. This example connects two local AXUDP peers.

```toml
mycall = "N0DIG"
[node]
call = "N0NODE"
ssid_lo = 0
ssid_hi = 2
search_paths = [["N0NODE-2", "N0HOP"]]
idle_minutes = 0

[[port]]
id = 0
type = "axudp"
port = 10090
peers = ["127.0.0.1:10190"]
digipeat = true
node_ssid = 0

[[port]]
id = 2
type = "axudp"
port = 10092
peers = ["127.0.0.1:10192"]
digipeat = true
node_ssid = 2
```

- Both ports still need `digipeat = true`. An unassigned input accepts only
  a configured neighbour on that port or a direct sender with mode `y`.
  The station call, if different, keeps its ordinary digipeater behaviour.
- Through the node call, UI and connected traffic use a static route, a learned
  route, a configured neighbour, a numeric port hop (0–15), a directly heard
  station or finally the addressed SSID, in that order. A numeric hop is removed.
  A heard station needs a port SSID. An exact heard SSID wins over the latest
  other SSID. If several ports have the addressed SSID the lowest port ID wins.
  No usable route means silence. A disabled output never falls back to the input.
- For example, an unheard destination via `N0NODE-2` on port 0 leaves on port 2
  via `N0NODE*`. The repeated hop carries the receiving port's SSID so the
  return path can select port 0. A required routing neighbour is inserted ahead
  of the next hop. The limit is eight digipeaters.
- A through SABM starts a separate connection to the target. The caller receives
  UA after the target accepts, DM on refusal and nothing on timeout. Each caller
  attempt sends one SABM. Each leg then handles its own acknowledgements. When
  one side disconnects, what the node has already acknowledged to it is
  delivered to the other side first; if nothing gets through for 60 s the rest
  is given up. A caller who disconnects during setup gets DM. A side that falls
  behind makes the other one wait: the node answers RNR and takes no more data
  from it until the slower side has caught up.
- A port with a `node_ssid` but without `digipeat = true` repeats and joins
  nothing. The log warns about this, about a misspelt or misplaced `node_ssid`,
  about an SSID in `[node] call` that `ssid_lo` replaces, and about a static
  route through your own station.
- UI frames cannot go round between nodes for ever: a copy of the same frame
  (source, destination, PID, text) that returns from somewhere else within 60 s
  and would go out on the same port again is dropped, as is a frame your station
  sent itself under the node's call and gets handed back, and more than 30 equal
  copies in 30 s. A beacon repeated over the same way is passed on each time.
- The 300 most recent direct transmitters are saved to `port_heard.json` on
  orderly shutdown. Entries for removed ports are ignored. If reassigning a
  port ID to another network, clear that file while the station is stopped.

**Internet and radio ports.** Enabling both lets AXUDP peers cause radio transmissions.
Leaving digipeating off blocks third-party repeating on that port. The node still accepts
local connections there. A logged-in user's `CONNECT` command can open an onward radio
link independently of the digipeater setting.

The digipeater preserves the control and information bytes, including FRMR diagnostics.
It can forward SABME, XID, TEST and SREJ even though the station's own links use modulo 8.

---

### 6.4 FlexNet apps and the `[flexapi]` profile

The `[flexapi]` section runs the FlexNet-API shim (`flux_flexapi`), so that unmodified FlexNet apps
(Paxon, flextalk, …) can use the station. Its `profile` decides where the shim's Windows objects
(the shared memory, the mutexes, the events) live, and so which apps and sessions can find it.

| `profile` | Object names | Original scheme | Who can attach |
|---|---|---|---|
| `"nt"` | `Global\`-prefixed, visible to all sessions | the 2002 kernel (`flexnet.dll`) | the 2002 `Flxapi32.dll`, which expects these names. **Required when the station runs as a Windows service** (session 0) |
| `"legacy"` | bare, local to the station's own desktop session | the 2000 kernel (FLEXCTL) | apps in the **same** desktop session. The original **2000** `Flxapi32.dll` attaches only to this one |

FluxNet's own `flxapi32.dll` (installed with "Support FlexNet apps") tries `nt`, then a legacy station
in session 0 (`global-legacy`), then the local names. So it finds the station under either profile.

**The norm is `nt`.** `legacy` is for old setups, such as a desktop station used with the original
2000 `Flxapi32.dll`.

**What the installer does:**
- A service install ("Run as a Windows service") writes `profile = "nt"`. On an upgrade it also
  switches an existing `[flexapi]` section to `"nt"` and logs the old line.
- A tray-only install writes `profile = "legacy"`.
- Unticking the service on a later upgrade does **not** switch the profile back.
- Without a `profile` line, the station uses `"legacy"`.

**Caveat: going from the service back to a tray/desktop station.**
- A station started in a desktop session **without admin rights** cannot create the `Global\`
  shared memory: outside session 0 that needs SeCreateGlobalPrivilege. This comes from the analysis
  of Windows' namespace rules (`sidecar/flux_flexapi/README.md`) and is **not verified live**.
- With `profile = "nt"` left in place, FlexNet apps then report "Kernel nicht geladen".
- So when you stop using the service and run the station from the tray launcher or `start.bat`,
  edit `station.toml` yourself:

```toml
[flexapi]
executable = 'C:\Program Files\FluxNet\flux_flexapi.exe'
profile = "legacy"
```

Going back to the service later, set `profile = "nt"` again (or let the installer do it by ticking
"Run as a Windows service").

**Version and ident texts.** By default the shim answers FlexNet's version queries with FluxNet's
own texts. `identical_strings = true` makes it answer exactly as FlexNet/32 does, for programs
that show or compare them: kernel version `3.3g` (`3.3g (WIN32)` with `profile = "legacy"`), an
AXUDP port's ident `AXIP UDP` and driver version `0.3` (`0.1` legacy), channel 15 `LOOP` /
`3.3g:4`, channel 16 `APPL`. Other port types keep FluxNet's names.
```toml
[flexapi]
identical_strings = true
```

**A program that stops reading.** With 200 received frames a program has not read on one
connection, FluxNet tells that station to wait (RNR) and takes no more data from it until only
100 are left. The station sends the rest then. A program that never reads again keeps the
connection waiting until it ends the connection or the shim releases it.

Installer details, including the VirtualStore and `Home` handling: [`dist/README.md`](../dist/README.md)
("Upgrading: the FlexNet-API shim and the service").

### 6.5 Terminal programs: WA8DED host mode (TNT)

Programs written for a TNC running TheFirmware (TF) talk WA8DED host mode (`JHOST1`) over a
serial line. FluxNet can stand in for that TNC: a `[[hostmode]]` entry gives one FluxNet port a
host-mode endpoint, over TCP (every OS) and/or a pseudo-tty (macOS, Linux). TNT is the first
program it was built for.

```toml
[[hostmode]]
port     = 0                  # the FluxNet port (its [[port]] id)
tcp      = 8100               # TCP on 127.0.0.1:8100; "0.0.0.0:8100" for every interface
pty      = "~/.fluxnet/tnc0"  # macOS/Linux: a serial device at this path
channels = 10                 # host channels 1..n; must equal TNT's tnc_channels
mycall   = "N0CALL-2"         # the own call (default: the station's mycall)
```

- **Channels.** Channels 1..n are AX.25 links on that port; channel 0 carries unproto (UI,
  `CQ` by default), the monitor and status texts. `channels` (1..254, default 10) must be the
  same number as the program's channel count; TNT's is `tnc_channels` (default 10). TNT
  rejects answers for any channel above it.
- **One client at a time.** The TCP listener serves one connection; another one is closed at
  once. Every new connection, and every new open of the pty, starts a fresh session in terminal
  mode, as a TNC does after power-on. When the client goes, its links are disconnected.
  `QRES` resets that session only (its links, its settings, back to terminal mode), never the
  station.
- **The own call** is the station's `mycall` unless the entry gives one; the program can change
  it with `I`. Incoming connects to that call are taken on the lowest free channel. If the
  node (`[node]`) or the FlexNet-API shim use the same call, they compete for its connects:
  give host mode its own SSID.
- **The pty.** The `flux_pty` sidecar (in the bundle next to `fluxnet/`; `FLUXNET_PTY` names
  another) creates the device and the symlink at `pty`; the symlink is removed when the station
  stops. A pseudo-tty starts in cooked mode, like a serial port, and macOS resets it whenever a
  program opens it: the program must set the line raw, as serial terminal programs do (TNT
  does, measured). Baud rate and handshake settings are accepted and have no effect.
- **TNT** (tested with TNT 1.9.2). Over TCP: `soft_tnc 2` and `device <host>:<port>`, e.g.
  `device 127.0.0.1:8100`. Over the pty: `soft_tnc 0` and `device` set to the `pty` symlink
  path, e.g. `device /home/you/.fluxnet/tnc0`. Either way `tnc_channels` must equal the entry's
  `channels`.
- **Windows** has no pseudo-ttys: use TCP. A program that needs a COM port can reach it
  through a virtual null-modem pair (com0com) with a COM-to-TCP bridge on one side, and a DOS
  program in DOSBox through a serial port set to `nullmodem` connecting to the TCP port. Neither
  setup has been tested; the bridge must pass the bytes unchanged (DOSBox's nullmodem needs its
  transparent option for that).

If the program stops fetching a channel's data (`G`), FluxNet tells that station to wait (RNR)
once 24 frames are waiting, and to go on when 8 are left. Nothing is lost.

What FluxNet does not do: most of a TF TNC's own parameters (`T`, `P`, `W`, `@T2` …) are stored
and reported back but change nothing. `F` (FRACK, 10 ms units; default 500 = 5 s) and `N`
(retries, default 10) set T1 and N2 of the links host mode opens; their other timing comes from
`[timing]`. The monitor shows frames as TF does, with the ` [DAMA]` tag for DAMA-marked frames. See
[decisions FD-18](decisions.md).

## 7. Running a node (the optional `flux_node` app)

`flux_node` is FluxNet's optional **node / BBS personality** — the analogue of loading `FLXNOD32.DLL`
on a classic FlexNet install. Include and start it, and your station also **answers connects** with a
command shell; leave it out (the default) and you have a plain station. Nothing else depends on it.

### 7.1 What a node does

- **Listens for connects to its SSID range.** A node serves its base callsign across a range of SSIDs
  (`ssid_lo`..`ssid_hi`, default **0..15**). This is how a node and an ordinary terminal can share one
  station: the node picks up connects addressed to a call **within its SSID range**, and connects to
  *other* SSIDs are left for whichever client owns them.
- **Answers a connect only once it has arrived:** while a digipeater in its path still has to repeat
  it, the node stays silent.
- **Greets each user** with a banner and a `=>` prompt, then runs a command shell. Ten lines in a row
  that are no command (blank lines included) end the session, so that a machine on the other end
  cannot keep it going for ever.
- **Keeps routing links apart from users.** A connect from a configured neighbour, on that neighbour's
  port, to the node call itself is the routing link: no banner, no prompt. Two FluxNet nodes list each
  other in `neighbors`, each by the other's exact node call. There is one link between them, whoever
  connects first; connects that cross become that same link.
- **Relays connects.** `CONNECT <call>` looks the destination up (§7.3), opens an outbound link with
  the **user's** callsign on the port that reaches it and splices the two connections together until
  either side drops.
- **Tracks heard stations** (MHeard), persisted via the data store.

### 7.2 The on-air command set your users see

Commands are **prefix-matched** and case-insensitive. For example, `C`, `CO` and
`CONNECT` all select the connect command. FluxNet currently offers these commands.

| Command | Abbreviation | What it does |
|---------|--------------|--------------|
| `CONNECT <call>` | `C <call>` | Connect to another station via the node. |
| `CONNECT <call> via <digi> [<digi> …]` | `C <call> v <digi>` | The same through digipeaters; the port is that of the first one. |
| `CONNECT` or `CONVERS` | `C` | With node port SSIDs, enter a numbered conversation channel. |
| `FIND <call>` | `F <call>` | Check connected users and destinations, then try configured search paths (§7.3). |
| `NODES` (or `DESTINATIONS`) | `N` | List the static routes and the destinations of the route table. |
| `USERS` | `U` | List users currently connected to the node. |
| `MHEARD` | `MH` | List stations the node has heard. |
| `INFO` | `I` | Node information (callsign, served SSID range, uptime). |
| `HELP` | `H` or `?` | Show the command list. |
| `BYE` (or `QUIT`) | `B` | Disconnect from the node (sends `73!`). |

A session looks like this from the user's side:

```text
[FluxNet node DB0XYZ-1]  type HELP
=> I
FluxNet node DB0XYZ-1  SSIDs: 0-15
uptime: 0d 3h 12m
=> C DB0ABC
*** trying DB0ABC ...
*** connected to DB0ABC
...(now relayed to DB0ABC until either side drops)...
=> BYE
73!
```

**Conversation channels.** On a node configured with port SSIDs, bare `C`,
`CONNECT` or `CONVERS` lists the node's users and asks `channel? `. Send a
number from 0 to 255 in the next message. Users on different ports and node
SSIDs can talk on the same numbered channel. Ordinary text goes to the other
participants. Public text and joins/leaves can be buffered for about two seconds.

| Conversation command | Effect |
|---|---|
| `/w` or `/w 7` | List all users or just channel 7. |
| `/c 7` | Switch to channel 7. Bare `/c` shows the current channel. |
| `/m N0CALL hello` or `/s N0CALL hello` | Send a private message to a logged-in user. |
| `/t N0CALL` | Direct subsequent text privately to that call. Bare `/t` restores public delivery. |
| `/q` | Return to the node prompt on the same link. |

Set `idle_minutes` under `[node]` to disconnect idle sessions after that many
minute boundaries without incoming user data. Zero (the default) disables it.
A download that is still arriving through the node counts as activity; other
users' conversation text does not. This timer also applies while choosing a
conversation channel. Separate privileged session exemptions are pending.

A conversation listener that falls 64 frames behind is removed from the channel
and told so. On an onward connection, a user who leaves does not lose what the
target has not yet taken: the node delivers it, then disconnects. A side that
takes data slowly makes the other one wait.

### 7.3 Onward connects and static routes

**Whose callsign.** As in FlexNet, an onward connect carries the **user's** callsign (SSID unchanged),
and the node's call is a digipeater that has already been passed: the target sees `USER via NODE*`, and
answers `TARGET > USER via NODE`. Through a routing neighbour the path is `NODE*, NEIGHBOUR`. Two users
may connect to the same target; the same callsign can hold only one onward connect to a target at a
time (`can't connect twice`). With port SSIDs (§6.3), the onward path keeps earlier
passed hops unless shortened at a routing station. The node marks its input SSID.
Without port SSIDs the path starts at the node.

**Without port SSIDs** the node looks in this order.

1. static routes (`[[route]]`),
2. the routing table (learned from neighbours),
3. the stations heard, on the port each was last heard on **directly**. A station heard only through a
   digipeater does not count; connect to it with `via`.

Otherwise the answer is `no route to <call>`. With port SSIDs, CONNECT uses
the selection order in §6.3 and reports `can't route` if no port is selected.
A neighbour can include its upper SSID and path, for example
`neighbors = [{call = "N0NBR-1", ssid_hi = 3, via = ["N0MID"]}]` on a port.

**Static routes** name the port for a destination, and if needed the digipeaters:

```toml
[[route]]
dest = "DL1XYZ"              # without an SSID: all SSIDs of this call
port = 2                     # the port's id (0 = the first [[port]])
# via = ["DB0ABC"]           # optional digipeaters
```

They win over learned routes, are shown by `NODES` as `(static)`, and are not advertised to neighbours.
An invalid entry is skipped with a warning in the log.

**FIND with port SSIDs** checks connected users and the routing table. An entry
in the heard list alone is insufficient. Configure `[node] search_paths` as a
list of paths, each starting with an own node SSID followed by any further
hops. Each path takes one to seven callsigns. With no paths no search is sent.
The node sends a polled UI with the requesting user marked as passed. A DM
on the return path can produce a `found via` result for that session. Treat it
as a hint. The reply does not carry a request ID and can be unsolicited.
A poll that reaches the node's own address can elicit a DM even with repeating off.

### 7.4 Neighbour links and automatic discovery

On a node with port SSIDs, each configured neighbour gets an AX.25 link
from the lowest served SSID. The endpoints exchange PID CE greetings, time
probes and take turns advertising route changes. A route can cover several
SSIDs. When a neighbour withdraws a route, the next eligible peer takes over.
These links operate independently of `digipeat`.

After a failed link the node waits 3 minutes before it calls again, but it
answers the neighbour's call at any time. Routes return at once when either
node is restarted, and within about 4 minutes after a break in the path has
ended.

**FluxNet neighbours must use `node_ssid` together.** A node without it cannot
exchange routes with one that has it. The link between them stays up, carries no
routes, and both logs say what to change.

**(X)Net neighbours** are set up like any other: in `neighbors`, on a station with
`node_ssid`. There is no setting for the kind of neighbour. FluxNet takes (X)Net's
shorter greeting, learns routes it sends without being asked, keeps the link when
requests for the turn cross, and measures again after 30 seconds when (X)Net has
not measured the link yet. **This was built from a description of how (X)Net
behaves and tested against a scripted stand-in. It has not yet been confirmed
with a real (X)Net** (a report with rc.4 saw no routes from one even with the
greeting accepted, cause unknown). FluxNet does not answer path queries, so (X)Net users see no
path through your node. If you try it, check that `NODES` shows destinations
learned from (X)Net and that (X)Net lists your node, and report what you see.

**Mode `a` can put traffic on air automatically.** Set `port_mode = "a"`
only on ports where you want to discover new neighbours. At a channel timing
scale of zero the node announces itself to `FLXNET` after about 2.1 seconds
and every 10.1 seconds thereafter. Slower channels can have longer intervals.
Hearing a new announcement can cause an immediate reply and an AX.25
connection. The lower callsign starts the connection after a short initial guard of at least 250 ms,
to allow the newly discovered peer to prepare its link. The node reserves
configured neighbours first and uses up to 20 slots in total for discovery.
Leave the letter out to keep automatic discovery off.

Anyone can send such an announcement with any call. Until a discovered call has
completed the routing greeting it is forgotten 30 s after its last
announcement (longer on slow channels) or at its first ordinary text, and it
gives way to a new call when all slots are taken. Until then, connects with
that call are treated as a routing link, not as a user's.

### 7.5 Legacy configuration and limits

The node **auto-starts from the station config**: add a `[node]` section and the daemon brings up an
L3 router, one inter-node routing link per `neighbors` entry, and the node personality.
In multi-port configurations the neighbour belongs to its configured port.

```toml
[node]
call     = "DB0XYZ"           # base callsign (default: mycall's call part)
ssid_lo  = 0
ssid_hi  = 15
neighbors        = ["DB0REL-1"]   # route-list exchange without node port SSIDs
search_neighbors = ["DB0REL-1"]   # FlexNet-Search flood list (default: = neighbors)
```

A `neighbors` or `search_neighbors` entry that is no callsign (say, an SSID other than 0..15) is skipped
with a warning in the log.

Omit `[node]` for a plain station. Without port SSIDs, `FIND <call>` answers from the static routes, the route table and
the stations heard, else floods a
`FlexNet-Search` toward `search_neighbors` (relaying inbound ones it can't satisfy, loop-prevented). A
few honest caveats remain:

- **No live RF field-test.** The node is covered by unit and loopback/shared-bus tests, but has **not
  been exercised on real RF**.
- Without port SSIDs a flooded FIND cannot report a remote result.
- The port-SSID rules, selected command responses, FIND replies, conversations and
  uncompressed neighbour routing have been checked with a live 2002 FlexNet node over AXUDP.
  The full command set, exact retry timing and discovery on real radio channels remain
  unverified. Compressed frames are unsupported, so the node does not offer compression.
  Congestion, abrupt radio loss and administrative commands remain open.

---

## 8. Troubleshooting

**"Connection refused" / can't reach the KISS port.**
FluxNet's TCP transport defaults to `127.0.0.1:8001`. Make sure your soundmodem is actually running
and listening on that port — in Direwolf, that is the `KISSPORT` line (the interop config uses
`KISSPORT 8001`), and you should see `Ready to accept KISS TCP client ... on port 8001` in its log.
Check `--host`/`--port` (or the `[transport]` section) match.

**The radio-less loopback connects but nothing comes back.**
On a single Direwolf instance feeding its own audio back, the receiver must run while transmitting.
Ensure **`FULLDUP ON`** is in the Direwolf config, and that the audio device name is **quoted** if it
contains a space (`ADEVICE "BlackHole 2ch"`).

**Serial device won't open.**
Check the exact device name for your OS (`/dev/ttyUSB0` or `/dev/ttyACM0` on Linux,
`/dev/tty.usbserial-XXXX` on macOS, `COM3` on Windows) and that you have permission to open it (on
Linux, your user may need to be in the `dialout` group). Remember `--serial` overrides `--host`/`--port`.

**Links time out or drop on a slow / busy channel.**
FluxNet adapts its retransmit timer automatically (it measures round-trip time and backs off per
retry), but the defaults assume a reasonably prompt link. On a slow or heavily contended half-duplex
channel, raise the timing values in `[timing]` — increase `t1` (base timer) and `t1_max` (the upper
bound), and if needed `n2` (retry count). On KISS ports FluxNet leaves TXDELAY and PTT to the
TNC/soundmodem and does no channel access itself (the KISS spec puts carrier sense there too; that
real TNC firmware does it is unverified). FluxNet's timers sit *above* that turnaround, so give them
enough headroom to cover one TXDELAY plus
the transmit time of a frame.

**"config error (...)" and the program exits.**
The TOML file couldn't be parsed or read. The message includes the path and the reason — check for
TOML syntax mistakes (quotes around strings, `path` written as a list `["DB0REL-1"]`, section headers
like `[transport]`).

**A config setting seems to be ignored.**
Two common causes: (1) a **CLI flag overrides the file** — flags always win; and (2) an unknown/typo
key is silently ignored. Re-check the key names against the table in [§3.2](#32-every-key-its-meaning-and-its-default).

**Where did my saved state go?**
Persisted state lives under `$FLUXNET_DATA`, or `~/.fluxnet` if that isn't set. (The `data_dir` TOML
key is not consumed today — use `FLUXNET_DATA`.) On Windows the tray launcher and the service use
different folders ([§3.3](#33-where-fluxnet-stores-its-data)).

---

## 9. Glossary

- **AX.25** — the amateur-radio data-link protocol FluxNet implements. FluxNet supports v2.x,
  modulo-8, connected mode.
- **KISS** — "Keep It Simple, Stupid": the simple framing used to shuttle raw AX.25 frames between a
  computer and a TNC/soundmodem, over serial or TCP. FluxNet speaks KISS to the radio side.
- **SSID** — the `-1`..`-15` suffix on a callsign (e.g. `N0CALL-1`), letting one operator run several
  distinct stations. A node serves a *range* of SSIDs.
- **Digipeater** — a station that repeats ("digipeats") frames on behalf of others to extend range.
  Each hop in a frame's path carries a "has-been-repeated" (H) bit so a frame isn't repeated twice.
- **Node** — a connectable station offering a command shell (INFO/NODES/USERS/…) and routing/relaying
  connections onward. In FluxNet this is the optional `flux_node` app.
- **QSO** — a contact/conversation. In FluxNet, a *connected-mode* QSO is a reliable, acknowledged
  AX.25 link.
- **UI frame** — an "Unnumbered Information" (unproto/connectionless) frame: one-shot, unacknowledged
  traffic such as a beacon. FluxNet sends these with `/beacon`.
- **PID** — the Protocol IDentifier byte in an AX.25 frame, saying what the payload is (plain text,
  IP, an inter-node routing exchange, etc.). FluxNet's router uses a dedicated inter-node PID.
- **T1** — the retransmit / acknowledgement timer. If an I-frame isn't acknowledged within T1, FluxNet
  polls and, if needed, retransmits. Default base **3000 ms**; the effective timeout adapts (see SRTT)
  and is bounded above by `t1_max` (default **30000 ms**).
- **T3** — the idle "keepalive" timer: on a quiet but still-connected link, FluxNet periodically checks
  the peer is still there. Default **180000 ms** (3 minutes).
- **N2** — the number of retransmission attempts before the link is declared dead. Default **4**.
  Where the measured round trip is short, FluxNet makes more, up to the time `t1` and `n2` describe
  (§3.2).
- **SRTT** — Smoothed Round-Trip Time: FluxNet measures how long acknowledgements actually take and
  keeps a smoothed estimate (α = 7/8), using it to set the retransmit timeout (`RTO`), doubling it per
  retry (exponential backoff) and applying **Karn's algorithm** (a retransmitted frame's ack is
  ambiguous, so it isn't measured). This keeps a fast link snappy and a slow link forgiving.

---

*Happy operating, and 73! Questions, corrections and on-air reports are all welcome — this manual is
kept in step with the code, so if something here doesn't match what you see, that's a bug worth
filing.*
