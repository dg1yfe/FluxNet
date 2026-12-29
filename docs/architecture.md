# FluxNet architecture

FluxNet is a modern, cross-platform AX.25 packet-radio stack: a Layer-2 connected-mode engine, a
Layer-3 router/digipeater, IP-over-AX.25, and pluggable radio channels — built in **Elixir/OTP** with
**Rust** at the native edges.

> This document is the **design & rationale**. For a module-by-module map of the whole stack (apps,
> dependency graph, process trees, data flow, status matrix), see **[stack.md](stack.md)**.

## Clean-room note (read first)

FluxNet is a **clean-room** implementation. This repository contains **only original work and
public-protocol facts**:

- **AX.25** (the on-air protocol) is an **open specification** — implementing it is not derived from
  any proprietary product.
- **Golden test vectors** (input → output pairs, e.g. a CRC of a known byte string) are **facts about
  a protocol**, not copyrightable expression.

No proprietary source code, binaries, or material derived from the code of any prior implementation
is included here or in this repo's history. Where FluxNet interoperates with a legacy system (the
Windows compatibility sidecar, §7), it re-expresses only the **public interoperability contract**
required for two programs to talk, and observed behaviour — never lifted from a prior
implementation. Studies of the original are kept outside this repository.

FluxNet reimplements **FlexNet** (PC/FlexNet / FlexNet/32) and aims to be a compatible replacement for
it; exactly what is compatible, and at what level, is tracked in
[`compatibility.md`](compatibility.md) — always via public protocol contracts, consistent with the
boundary above.

## 1. Goals / non-goals

**Goals**
- Faithful, standards-correct **AX.25 v2.x** connected-mode L2 (SABM/UA/DISC/DM/I/RR/RNR/REJ/FRMR),
  timers (T1/T3), retransmission, and a table-driven state machine.
- **L3 routing / digipeating** and **IP-over-AX.25** (AMPRNet 44/8).
- **Cross-platform**: Windows (prime), Linux, macOS — user space only, no kernel driver.
- **On-air interoperability** with existing AX.25 stations and networks, and **file-format
  compatibility** for route/IP tables where useful (import/export).
- On Windows, **run unmodified legacy 32-bit packet-radio client apps** on the FluxNet core (§7).

**Non-goals (initially)**
- Cloning any product's binary/DLL ABI (we provide an *IPC-contract* compatibility surface instead).
- Raw hardware modems (parallel/soundcard/USB) in the first releases — target KISS/network first,
  hardware later behind the same channel contract.
- Depending on any OS-provided AX.25 stack (e.g. the Linux kernel `net/ax25`): it is unmaintained and
  Linux-only. FluxNet owns its L2/L3.

## 2. Why Elixir/OTP + Rust

A packet stack is **many concurrent links, each a small state machine with timers, running forever,
tolerant of faults** — the problem the BEAM (Erlang VM) was designed for.

| Need | BEAM/OTP mechanism |
|------|--------------------|
| A protocol state machine per link | **`gen_statem`** — OTP's behaviour built for network FSMs (state/event/generic timeouts, event postponing) |
| Thousands of concurrent links, isolated | one **lightweight process** per link (~300 B), private heap + GC |
| Per-link timers (T1/T3, retransmit) | per-process timeouts — no global tick needed |
| Never take the whole node down on one bad frame | **supervision trees**; a crashed link restarts, others unaffected |
| Byte-exact frame/table parsing | Erlang **bit syntax** (`<<Dest:7/binary, Ctrl, PID, Info/binary>>`) |
| Stay on the air across upgrades | **hot code loading** |
| Windows + Linux + macOS | BEAM is officially supported on all three |

**Rust** covers the native edges only (§6): pure hot paths as NIFs, and the Windows compatibility shim
as an isolated sidecar. Everything else is idiomatic Elixir.

## 3. Component overview

```
                      ┌──────────────────────────────────────────────┐
   legacy 32-bit ───▶ │  flux_flexapi sidecar (Rust, Windows only)    │
   client apps        │  shared-memory IPC  ⇄  Erlang Port (stdio)    │
                      └───────────────────────┬──────────────────────┘
                                               │
   modern clients ───▶ flux_client (CLI/API) ──┤
                                               ▼
                    ┌───────────────────────────────────────────────┐
                    │  flux_core  (Elixir/OTP)                        │
                    │   • L2 engine: one gen_statem per link          │
                    │   • L3 router / digipeater                      │
                    │   • link/QSO supervision + service lifecycle    │
                    │   • IP-over-AX.25                                │
                    │        uses flux_native (Rust NIF) for          │
                    │        CRC / callsign / framing                 │
                    └───────────────────────┬───────────────────────┘
                                            ▼   (channel behaviour)
                    ┌───────────────────────────────────────────────┐
                    │ flux_channel: KISS, AXUDP/AXIP, 6PACK         │
                    └───────────────────────┬───────────────────────┘
                                            ▼
                                     radio / network
```

- **`flux_core`** (Elixir/OTP) — the brain. L2 `gen_statem` per link, L3 router, link supervision, the
  service/daemon lifecycle (start / run / stop). Calls `flux_native` for byte-exact primitives.
- **`flux_native`** (Rust NIF via `rustler`, shipped with `rustler_precompiled`) — pure, hot,
  non-blocking primitives: **CRC-16/X-25**, **callsign codec**, **AX.25/KISS framer**, **6PACK codec**.
- **`flux_channel`** — the channel-driver behaviour (§5) plus built-in drivers: **KISS over serial**
  (`circuits_uart`), **KISS over TCP** (`gen_tcp`), **AXUDP** (`gen_udp`), **AXIP** (raw `:socket`),
  **6PACK over serial** (`circuits_uart`).
- **`flux_client`** — a reference terminal + CLI over the core API (a modern `flextalk`).
- **`flux_hostmode`** — WA8DED host mode (`JHOST1`) on a port, over TCP or a pty
  (`sidecar/flux_pty`), so terminal programs written for a TNC (TNT) can use FluxNet (FD-18).
- **`sidecar/flux_rawfd`** (Rust) — the privileged fd-passing helper: opens the AXIP raw socket and
  hands its fd to the unprivileged core (FD-12); the only component that needs `CAP_NET_RAW`/root.
- **`sidecar/flux_flexapi`** (Rust, Windows only) — the legacy-client compatibility surface (§7),
  isolated in its own process; **`sidecar/flxapi32`** is FluxNet's own client-side `flxapi32.dll`.

## 4. The L2 engine

AX.25 connected-mode is a textbook protocol FSM, so each link is a **`gen_statem`** process holding
that link's control block as its data (peer/own callsigns, V(S)/V(R)/V(A) sequence vars, the
I-frame send queue, T1/T3 timers, retry counter). States follow the AX.25 standard:
`disconnected → awaiting_connection → connected ⇄ timer_recovery`, with `awaiting_release` for
teardown. Incoming events are decoded frames and timer expiries; outgoing actions enqueue frames to
the channel. A `DynamicSupervisor` + `Registry` owns the set of live links (the modern equivalent of
a fixed QSO table, but dynamic and isolated). This is standards-driven; FluxNet's FSM is written
against the public AX.25 specification.

**Implemented (v2.x, modulo-8):** SABM/UA/DISC/DM link setup/teardown; I-frames with a `k`-frame send
window and RR acknowledgement; **REJ** error recovery in both directions; the **timer-recovery** state
driven by T1 with a polled RR(P=1) enquiry up to N2 attempts; **RNR** flow control (honour, poll and resume a
busy peer; while its own owner is busy, take no I-frames, then ask for them again); the **T3** idle keepalive; N(R) window validation (out-of-window ⇒ DM + disconnect); and
P/F semantics (a command with P=1 is answered by a response with F=1). **Not yet built:** SREJ,
extended (modulo-128) sequencing, connected-mode segmentation. **DAMA** master and slave are
built on top (`FluxChannel.Dama`, FD-20).

**Digipeating & UI.** Frames carry a digipeater path (up to 8 hops, each with a has-been-repeated H
bit). A link may connect *via* a path (`:path` option); the responder auto-reverses the path for its
replies. `FluxCore.AX25.Digipeater` implements the repeat rule (repeat when we are the next
un-repeated hop; set the H bit — natural loop prevention), and `FluxChannel.DigipeaterNode` is a
standalone digipeater over any channel's monitor stream. **UI** (unnumbered information) frames provide
connectionless traffic (beacons/APRS-style), also over a digipeater path.

**Adaptive timing & half-duplex.** The retransmit timeout is not fixed: the link measures the
round-trip time of acknowledged I-frames and keeps a smoothed estimate (**SRTT**, α = 7/8 — the same
adaptive-timing idea as FlexNet's links), applying **Karn's algorithm** (a retransmitted
frame's ack is ambiguous, so it is not measured). The effective timeout is `RTO = SRTT`, **doubled per
retry** (exponential backoff) and bounded to `[100 ms, t1_max]`. This keeps a fast link responsive
while backing off gracefully on a slow/contended **half-duplex** channel. On real half-duplex radio
FluxNet does **no channel access** on KISS ports: it hands each frame to the TNC/modem at once and
sends no KISS parameter frames. The KISS spec (Chepponis/Karn 1987, §4/§6) puts carrier sense and
p-persistence in the TNC (defaults P = 63, SlotTime 100 ms); whether a given TNC firmware really does
that is **unverified**. FluxNet's job is the L2 timing, so
`t1`/`t1_max` are set generously enough to cover one TXDELAY + turnaround (the defaults, and Direwolf's
`FULLDUP`, are discussed in [`integration/direwolf/`](../integration/direwolf/)).

## 5. Channel-driver contract

All channels sit behind **one Elixir behaviour** so the core is transport-agnostic (probe / init /
start / receive / send). Each channel is a supervised process; *how* it moves bytes is a local
implementation choice:

| Channel | Implementation | Native code? |
|---------|----------------|--------------|
| KISS over TCP | `gen_tcp` (`KISS.TCP`, reconnecting) | none |
| KISS over serial | `circuits_uart` (`KISS.Serial`) | none |
| AXUDP | `gen_udp` (`AXUDP`; UDP port 93, FCS + source-peer auth) | FCS NIF |
| AXIP | raw `:socket` (`AXIP`; IP proto 93, FCS + source-IP auth); fd from the `flux_rawfd` helper so the core stays unprivileged (FD-12) | FCS NIF + Rust helper |
| 6PACK over serial | `circuits_uart` (`SixPack.Serial`) | 6PACK codec NIF |
| (future) soundcard/DSP modem | dirty NIF or sidecar | Rust |
| (future) hardware modems | sidecar | Rust |

Both KISS transports take an optional **host↔TNC link CRC** (`crc: :none | :rmnc | :smack`, also in
`station.toml`): **RMNC** — the FlexNet-lineage CRC (cmd `0x20`, residual `0x7070`; DK7WJ) — or
**SMACK** (CRC-16/ARC, cmd MSB `0x80`; DL5UE/DK5SG). RX verifies and strips it, dropping failures.
KISS framing/escaping and the AX.25 frame CRC are shared primitives from `flux_native`; **AXUDP**
appends/verifies the CRC-16/X-25 FCS (reusing `fcs_append/fcs_check`) and authenticates datagrams by
source IP:port; **AXIP** carries the identical payload over a raw `:socket` (IP protocol 93, no UDP
header — it strips the IP header on receive and authenticates by source IP); **6PACK** uses the
`sixpack_encode/decode` NIFs (6-bit packing + additive checksum) behind a pure `FluxChannel.SixPack`
framer/deframer. Because everything hides behind the behaviour, a channel can change its transport
(pure Elixir → port → NIF → sidecar) without touching the core. All working channels are selectable
from `station.toml` (`[transport] type = "tcp"|"serial"|"axudp"|"axip"|"6pack"`).

**Multiple ports.** A station can run **N channels at once** — list a `[[port]]` per frequency (each
its own transport + optional digipeater + inter-node neighbours), named `FluxStation.Channel<id>`.
With a `[node]`, the node runs a listener on every port and **routes a CONNECT out the port its
next-hop is on** — the FlexNet-node capability (FlexNet packs ≤15 ports in one kernel), here with no
fixed port cap. The routing core (`FluxCore.L3.Router`) is already channel-agnostic; each neighbour
carries the `tx`/`attach` of its own port, so cross-port egress falls out of the route's next-hop.

## 6. Native-code boundary policy (NIF vs. sidecar)

Rust runs either **in-process** (a NIF, fast but shares fate with the VM — a crash or block hurts the
whole node) or **out-of-process** (a sidecar, isolated and supervised, at the cost of an IPC hop that
is negligible at packet-radio rates). FluxNet decides **per component**, by *blocking + trust +
crash-blast-radius*:

- **NIF** — only for *pure, short, non-blocking, trusted* compute: CRC, callsign codec, framer. A
  future DSP modem (heavy but trusted compute) may use a **dirty NIF**.
- **Sidecar** — for anything that *blocks, owns OS resources, or needs privilege, or handles untrusted
  external input*: the Windows compatibility shim (§7), and the **`flux_rawfd` helper** — the AXIP raw
  socket needs `CAP_NET_RAW`/root, so a tiny privileged helper opens it and hands the **file descriptor**
  to the unprivileged core over a Unix socket (`SCM_RIGHTS`), then exits; the core wraps the fd with
  `:socket.open(Fd, …)` and all AXIP I/O runs unprivileged. The core is never elevated (FD-12).
- **Neither** — ordinary network/serial channels are pure Elixir or a managed port.

Spectrum, most-coupled → most-isolated: normal NIF → dirty NIF → managed port → sidecar process →
separate node. Pick the least isolation that is *safe* for the component.

## 7. Windows legacy-client compatibility (optional, Windows only)

On Windows, legacy 32-bit packet-radio clients talk to their kernel through a **user-space
shared-memory RPC** (a named shared-memory region + request/reply events + a lock). FluxNet can serve
that same contract so **unmodified legacy clients run on the FluxNet core**.

- It is an **isolated Rust sidecar** (`sidecar/flux_flexapi`) — it owns the Windows named objects, does
  the fiddly platform FFI, and handles input from *untrusted external client processes*, so it must
  not share fate with the core (per §6). The core runs it as a supervised Erlang Port and talks to it
  over stdin/stdout (`FluxChannel.FlexApi.Gateway`).
- A **64-bit core can serve 32-bit clients**: Windows named kernel objects are bitness-agnostic and
  the shared record is a fixed-offset byte layout with no pointers crossing the boundary.
- This is expressed strictly as an **interoperability contract** (what two programs must agree on to
  talk), and it is **Windows-only** — the portable core carries no platform-specific code for it.

## 8. Testing & acceptance

- **Golden vectors** (`test/vectors/`) — authoritative input→output pairs for the pure primitives
  (CRC-16/X-25, callsign codec, KISS/AX.25 framing, **RMNC/SMACK link CRCs**, **6PACK codec**) and
  protocol behaviours. They are
  **protocol facts** and are the **acceptance gate**: the Rust NIFs and Elixir modules must reproduce
  them bit-exactly. (Elixir: ExUnit; Rust: `cargo test`.)
- **Property-based tests** (StreamData) for encode/decode round-trips and FSM invariants.
- **Two-node lab** over KISS-loopback / AXUDP for connected-mode conformance.
- **Differential testing** (Windows): drive the compat sidecar with a legacy client and compare
  behaviour against the reference.

## 9. Deployment & persistence

- **Config**: a station is described in a user-editable **TOML** file (`FluxCore.Config`) —
  identity, transport, timing, default digipeater path — passed with `--config`; CLI flags override
  it (defaults < file < flags).
- **State**: machine-written state persists atomically as JSON under a data directory
  (`$FLUXNET_DATA`, else `~/.fluxnet`) via `FluxCore.Store` (temp-file + rename). The store is the
  foundation the future route table (L3) will reuse; heard-station logs and similar tables layer on
  the same primitive.
- Ship a **`mix release`** (bundles the runtime). Windows service via **`erlsrv`**; Linux **systemd**;
  macOS **launchd**; plus a `--foreground` console mode.
- Rust NIFs shipped **precompiled** (`rustler_precompiled`) so end users need no Rust toolchain.
- **AXIP only:** build the `flux_rawfd` helper (`mix flux.rawfd`, bundled into the release `priv/`) and
  grant *it alone* the raw-socket privilege — `setcap cap_net_raw+ep flux_rawfd` (Linux) or setuid root
  (macOS/BSD). The core service itself runs unprivileged (FD-12). Not needed for KISS / AXUDP / 6PACK.
- **Nerves** is an option for a turnkey Raspberry-Pi packet-node appliance.

## 10. Roadmap

1. **KISS-first vertical slice** (MVP): primitives (CRC/callsign/framer) as Rust NIFs → KISS channel
   (serial + TCP) → minimal connected-mode L2 `gen_statem` (SABM/UA/I/RR + T1) → tiny CLI client;
   one real QSO end-to-end, gated on the golden vectors. — **done** (verified against Direwolf 1.8.1).
2. ✅ **Full connected mode** (REJ/RNR/timer-recovery/T3/adaptive-T1), **digipeating**, **UI** beacons.
3. ✅ **L3 distance-vector router** + on-air neighbour binding + routed-CONNECT relay.
4. ✅ **Optional node/BBS personality** (`flux_node`) — SSID-range demux, command shell, MHeard.
   *(Live/field testing of the node, auto-start from station config, and the reactive `FIND` UI flood
   are deferred.)*
5. ✅ **More channels: AXUDP** (`gen_udp`, port 93), **AXIP** (raw `:socket`, IP proto 93), and **6PACK**
   over serial (`SixPack.Serial` + `sixpack_encode/decode` NIFs) — all selectable from `station.toml`.
   *(AXIP needs `CAP_NET_RAW`/root for the raw socket; 6PACK not yet driven by physical TNC hardware.)*
6. ◐ **IP-over-AX.25** (TUN interface: the `flux_tun` sidecar on Linux, macOS and Windows) — datagram
   and connected mode, forwarding radio to radio (FD-14, FD-15). *(The `IPR.FPR` import and a live
   comparison with the original remain; see [compatibility.md](compatibility.md).)*
7. ◐ Windows legacy-client compatibility sidecar (`flux_flexapi` + `flxapi32`) — implemented, awaiting
   on-Windows validation ([compatibility.md](compatibility.md)).
8. ⏳ Hardware modems (soundcard/DSP, then USB/parallel) behind the channel contract.
9. ✅ **Bit-exact legacy inter-node wire-compat** — `L3.Protocol.FlexNet` speaks the FlexNet PID-`0xCE`
   ASCII routing grammar (selectable per neighbour, two nodes converge over a real link) **and the
   `FIND`/`FlexNet-Search` frame** (searched call in the UI/PID-`0xF0` DEST address; `find_frame/3` +
   `find_target/1`) **and cost-compatibility** (`Neighbor` `cost: :rtt` seeds the per-hop base cost from
   the measured L2 SRTT in 100 ms units, as FlexNet does). The node personality now **emits, answers and
   relays `FIND`/`FlexNet-Search` floods** (`FIND <call>` command; TTL seen-set for loop prevention).
   The node **auto-starts from a `[node]` config section** (router + FlexNet neighbours + `FluxNode`,
   all wired to the station channel; `flux_node` stays release-omittable). *(Node-command wire-compat and
   live RF field-testing remain.)*
10. ◐ **FlexNet port MODE features** — `x` (TX off), `u` (refuse a DAMA master), **DAMA slave**, `m`
    (**DAMA master**) and `s` (shared-transmitter turns), configurable per port: built and tested
    (FD-17, FD-20); verification of DAMA against the original on air remains. This is part of the goal of reaching
    **FlexNet's complete feature set** ([FD-13](decisions.md), [compatibility.md](compatibility.md)).
