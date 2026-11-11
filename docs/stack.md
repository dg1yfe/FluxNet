# FluxNet stack reference

A module-by-module map of the whole FluxNet stack: the apps, what each module does, how they depend
on one another, the runtime process tree, and how a frame flows in and out. For *why* the stack is
shaped this way (the Elixir/OTP + Rust rationale, the native-boundary policy, the clean-room note),
see [architecture.md](architecture.md); for the decisions, [decisions.md](decisions.md).

FluxNet is a `mix` **umbrella** of seven apps (`flux_core`, `flux_native`, `flux_channel`, `flux_client`,
`flux_station`, `flux_node`, `flux_web`). The engine is Elixir/OTP; a small Rust NIF crate holds
the byte-exact hot paths. Nothing depends on an OS-provided AX.25 stack.

> **Coverage note:** the maps below do not yet draw the later parts: IP over AX.25 (`FluxCore.IP`,
> `FluxChannel.IP.Gateway`, the `flux_tun` sidecar), the AS296 channel (`flux_as296`), the FlexNet-API
> shim (`flux_flexapi`, `flxapi32`), host channel access (`ChannelAccess`, `TxQueue`) and the web
> console (`flux_web`). The status matrix (§11) lists them.

## 1. Layers & apps

```
                       ┌───────────────────────────── clients ─────────────────────────────┐
   user @ terminal ──▶ │ flux_client (mix flux.client)          flux_station (daemon/service)│
                       │  Session + CLI + beacon/monitor         supervised channel + digi   │
                       └───────────────────────────┬───────────────────────────────────────┘
                                                   ▼
   ┌──────────────────────────── flux_core (Elixir/OTP — the engine) ───────────────────────────┐
   │  L2.Link (gen_statem, one per link)   AX25.Frame / AX25.Address (codec)   AX25.Digipeater    │
   │  Config (TOML)      Store (atomic JSON)      Application (Registry + LinkSupervisor)          │
   └───────────────────────────────────────────┬───────────────────────────────────────────────┘
                                                ▼   (FluxChannel behaviour: send_frame/attach)
   ┌────────────────────────────────── flux_channel (transports) ──────────────────────────────┐
   │  KISS codec   KISS.TCP (gen_tcp, reconnect)   KISS.Serial (circuits_uart)                   │
   │  AXUDP (gen_udp)   AXIP (raw :socket)   SixPack.Serial (circuits_uart)                      │
   │  DigipeaterNode   Loopback / SharedBus+BusChannel (dev/test)                                │
   └───────────────────────────────────────────┬───────────────────────────────────────────────┘
                                                ▼   (KISS framing via flux_native NIF)
   ┌────────────────────────── flux_native (Rust NIFs via rustler) ────────────────────────────┐
   │  crc16_x25 · fcs_append/fcs_check · build_call/strcall · kiss_crc · kiss_frame · sixpack     │
   └───────────────────────────────────────────────────────────────────────────────────────────┘
                                                ▼
                                         radio / network
```

**Dependency graph** (arrows = "depends on"):

```mermaid
graph TD
  client[flux_client<br/>terminal]
  station[flux_station<br/>daemon]
  node[flux_node<br/>node personality — OPTIONAL]
  core[flux_core<br/>engine]
  chan[flux_channel<br/>transports]
  native[flux_native<br/>Rust NIFs]
  toml([toml])
  rustler([rustler])

  client --> core
  client --> chan
  station --> core
  station --> chan
  node --> core
  node --> chan
  chan --> core
  chan --> native
  core --> toml
  native --> rustler
```

**`flux_node` is optional** — it is a self-contained OTP application that nothing else depends on, so a
release that doesn't include it (the default) is a plain station (L2/L3/channels/client). Include and
start it and the station also answers connects to its SSID range with a command node. This mirrors a
FlexNet install *with* vs *without* `flxnod32.dll`.

Note the deliberate seam: **`flux_core` does not depend on `flux_native`.** On-air AX.25 frames carry
no FCS (the TNC/modem appends it), so the L2 frame codec is pure Elixir; the Rust primitives
(CRC/KISS) are needed only at the KISS wire edge, which lives in `flux_channel`.

## 2. `flux_native` — Rust NIFs (the byte-exact hot paths)

Pure, short, non-blocking, trusted compute, exposed to the BEAM as NIFs (`rustler`). One Elixir facade
`FluxNative` (`apps/flux_native/lib/flux_native.ex`) over `native/flux_native/src/lib.rs`. Every
function is held bit-exact to the golden vectors in `test/vectors/` (the acceptance gate).

| Function | Purpose |
|----------|---------|
| `crc16_x25/1` | AX.25 FCS (CRC-16/X-25: poly `0x8408` reflected, init/xorout `0xFFFF`, residual `0xF0B8`) |
| `fcs_append/1`, `fcs_check/1` | append / verify the little-endian FCS (Elixir helpers over `crc16_x25`) |
| `build_call/1`, `strcall/1` | text ⇄ 7-byte internal callsign (SSID, caret notation, space/comma rules) |
| `kiss_crc/1` | **RMNC** KISS link CRC (non-standard CRC-16; == TheNetNode `rmnc_crc`, DK7WJ) |
| `smack_crc/1` | **SMACK** KISS link CRC (CRC-16/ARC; DL5UE/DK5SG) |
| `kiss_frame/3` | full KISS wire frame: FEND/FESC escaping + optional link CRC (`crc_mode` none/rmnc/smack) |
| `sixpack_encode/2`, `sixpack_decode/1` | 6PACK serial-TNC packet codec (6-bit packing + additive checksum; SOF/EOF framing) |

Held bit-exact to the golden vectors (facts about the open protocols); distributable via
`rustler_precompiled` so end users need no Rust toolchain.

## 3. `flux_core` — the protocol engine (Elixir/OTP)

The brain. No transport code, no native code — pure protocol + state + persistence.

| Module | Responsibility |
|--------|----------------|
| `FluxCore.Application` | OTP app: starts a `Registry` (`FluxCore.Registry`) + a `DynamicSupervisor` (`FluxCore.LinkSupervisor`) — the modern, isolated replacement for the original's fixed QSO table |
| `FluxCore.AX25.Address` | on-air callsign codec (`<<1` shift, SSID octet), command/H-bit helpers (`repeated?`, `mark_repeated`, `same?`), `parse`/`to_string` |
| `FluxCore.AX25.Frame` | AX.25 v2.0 frame **encode/decode** — I/S/U control bytes, digipeater path (with H-bits), PID/info, command/response C-bit; constructors `sabm/ua/disc/dm/rr/rnr/rej/info/ui` |
| `FluxCore.AX25.Digipeater` | pure repeat rule: repeat iff we are the next un-repeated hop, set its H-bit (natural loop prevention) |
| `FluxCore.L2.Link` | **the connected-mode L2 engine** — a `gen_statem`, one process per link (§5) |
| `FluxCore.Config` | user-editable **TOML** station config → `%Config{}`; `load/1`, `from_map/1`, `merge/2` (defaults < file < CLI) |
| `FluxCore.Store` | **atomic JSON persistence** to a data dir (`$FLUXNET_DATA` else `~/.fluxnet`): write-temp + rename |
| `FluxCore.L3.Route` / `FluxCore.L3.RouteTable` | the **distance-vector route table** (pure): `learn` (per-hop cost add), `best`, `advertise` (split-horizon), `expire` (aging) |
| `FluxCore.L3.Router` | the **L3 router process**: neighbours + periodic advertise/age, `resolve/2`, `find/2`, `learn/3` |
| `FluxCore.L3.Protocol` | inter-node exchange **wire codec** — FluxNet's native format (advertise / find / found) |
| `FluxCore.L3.Protocol.FlexNet` | **bit-exact legacy** FlexNet inter-node codec (PID `0xCE` ASCII messages `0/1/2/3/4` + route entries) + the `FIND`/`FlexNet-Search` frame (searched call in the UI/PID-`0xF0` DEST; `find_frame`/`find_target`) — on-air interop with real FlexNet nodes |
| `FluxCore.L3.Neighbor` | binds a router neighbour to a **real connected L2 link** (inter-node PID `0xCE`): pushes/receives advertisements, reconnects; **`:protocol`-pluggable** (native or FlexNet); `cost: :rtt` re-costs from the measured L2 SRTT in 100 ms units (`Link.srtt/1` + `Router.set_neighbor_cost/3`), matching FlexNet's RTT metric |
| `FluxCore.L3.Relay` | **splices two connected links** into a relayed path (a routed CONNECT) |

## 4. `flux_channel` — transports & the channel contract

Everything that moves bytes to/from a medium sits behind one behaviour, `FluxChannel`
(`send_frame/2`, `attach/4`; transports also expose `monitor/2`). RX frames are KISS-deframed, AX.25-
decoded, and routed to the `L2.Link` matching the frame's `{local, remote}` callsign pair; every heard
frame is also fanned out to monitor subscribers.

| Module | Role |
|--------|------|
| `FluxChannel` | the behaviour (transport contract) |
| `FluxChannel.KISS` | KISS framing/deframing codec (`frame/2` via `FluxNative.kiss_frame`; `deframe/2` de-escaper with partial-frame remainder). Optional link CRC `crc: :none \| :rmnc \| :smack` — RX verifies + strips it and drops CRC-failures |
| `FluxChannel.KISS.TCP` | KISS over `gen_tcp` (Direwolf/soundmodem/UZ7HO/another node); **opt-in auto-reconnect**; `:crc` option |
| `FluxChannel.KISS.Serial` | KISS over a hardware TNC via `circuits_uart`; `:crc` option |
| `FluxChannel.AXUDP` | **AX.25 over UDP/IP** via `gen_udp` (port 93): appends/verifies the CRC-16/X-25 FCS, authenticates by source IP:port |
| `FluxChannel.AXIP` | **AX.25 over raw IP** (proto 93) via OTP `:socket`: same FCS payload, strips the IP header on RX, authenticates by source IP. `socket_source: :helper` (default) gets the fd from `flux_rawfd` so the core stays unprivileged (FD-12); `:direct` opens in-process |
| `FluxChannel.RawFd` | receives a raw-socket fd from the privileged `flux_rawfd` helper (Unix socket + `SCM_RIGHTS`) and wraps it with `:socket.open(Fd, …)`; `mode: :udp` for unprivileged testing |
| `FluxChannel.SixPack` | **6PACK** framing/deframing codec (`frame/2` via `FluxNative.sixpack_encode`; a streaming `deframe/2` that collects 6-bit data between SOF-class bytes and skips control bytes) |
| `FluxChannel.SixPack.Serial` | 6PACK over a serial TNC via `circuits_uart` (emits the PTT/priority byte, strips TXD on RX) |
| `FluxChannel.DigipeaterNode` | a standalone **digipeater**: subscribes to a channel's monitor stream, repeats frames whose next hop is us |
| `FluxChannel.Loopback` | in-memory 2-endpoint channel (dev/test) — pipes A↔B through real KISS framing |
| `FluxChannel.SharedBus` + `FluxChannel.BusChannel` | in-memory **shared medium with a reachability topology** + a `FluxChannel` over it — for multi-node/digipeater tests (e.g. A↔DIGI↔B) |

Planned behind the same behaviour: hardware modems (soundcard/DSP, then USB/parallel).

## 5. The L2 engine (`FluxCore.L2.Link`) in detail

AX.25 connected-mode is a textbook protocol FSM, so each link is a `gen_statem` process whose data is
that link's control block (own/peer address, digipeater `path`, `V(S)/V(R)/V(A)`, the I-frame send
queue + unacked list, T1/T3, retry counter, `peer_busy`/`reject_sent`, and the adaptive-timing `srtt`).

- **States:** `disconnected → awaiting_connection → connected ⇄ timer_recovery`, plus
  `awaiting_release` for teardown.

```mermaid
stateDiagram-v2
  [*] --> disconnected
  disconnected --> awaiting_connection: connect / send SABM
  disconnected --> connected: rx SABM / send UA
  awaiting_connection --> connected: rx UA
  awaiting_connection --> disconnected: rx DM / T1×N2
  connected --> timer_recovery: T1 or T3 expiry / poll RR(P=1)
  timer_recovery --> connected: valid N(R) / recovered
  timer_recovery --> disconnected: T1×N2 / send DM
  connected --> awaiting_release: disconnect / send DISC
  connected --> disconnected: rx DISC / send UA
  awaiting_release --> disconnected: rx UA or DM
```
- **Implemented (v2.x, modulo-8):** SABM/UA/DISC/DM; I-frames with a `k`-frame window + RR ack;
  **REJ** recovery both ways; **timer-recovery** (T1 poll RR(P=1) up to N2); **RNR** flow control;
  **T3** idle keepalive; N(R) window validation (out-of-window ⇒ DM + disconnect); P/F semantics;
  **digipeating** (connect via a path; responder auto-reverses it); **UI** frames.
- **Adaptive timing:** measured RTT → smoothed **SRTT** (α = 7/8, Karn's algorithm); `RTO = SRTT`
  doubled per retry, bounded `[100 ms, t1_max]`.
- **API:** `start_link/1` (`:local`,`:remote`,`:tx`,`:owner`,`:path`,`:t1`,`:t3`,`:t1_max`,`:n2`),
  `connect/1`, `send_data/2`, `disconnect/1`, `deliver/2` (channel → link). Notifies the owner with
  `{:l2, link, :connected | {:data, bin} | {:disconnected, reason}}`.
- **Not yet:** SREJ, extended (modulo-128) sequencing, segmentation, DAMA.

### The L3 router (`FluxCore.L3.*`)

A **distance-vector** router modelled on the FlexNet auto-router's observable behaviour (FD-10). `RouteTable` (pure)
learns destinations from neighbours' advertisements, adding the per-hop link cost, keeps the lowest-cost
next hop (refreshing from the current next hop even if its cost rose), applies **split-horizon** when
advertising, ages out stale learned routes, and never overrides a locally-owned destination. `Router`
(a GenServer) wraps it: registers neighbours (each with a base link cost and a `send` callback),
periodically advertises (split-horizon) + ages, and answers `resolve/2`. `Protocol` serialises the
exchange (`R`/`F`/`V` lines) for transport over a real connected link.

The **engine and its on-air binding are tested**: `RouteTable`/`Router` converge with correct
accumulated cost, split-horizon stability and aging; **`Neighbor`** runs the DV exchange over *real*
connected L2 links (inter-node PID `0xCE`) — two nodes converge over the air, and with the
**bit-exact FlexNet wire codec** (`Protocol.FlexNet`, selectable per neighbour) they converge using the
legacy on-air grammar; **`Relay`** splices two
links for a routed CONNECT. **Pending:** the reactive `FIND` UI flood and a node/BBS personality
(accept incoming connects, parse `C <dest>`, resolve → relay), plus optional bit-exact legacy
wire-compat (a `Protocol` swap). The metric will derive from each link's SRTT (already measured, §5).

## 6. `flux_client` — the interactive terminal

A modern *flextalk* / console TNC.

| Module | Role |
|--------|------|
| `FluxClient.Session` | owns one `L2.Link`, relays L2 events to a subscriber as `{:flux, session, event}`; transport-agnostic (caller supplies `:tx` and an `:on_link` wiring hook) |
| `FluxClient.CLI` | the interactive loop (line in / async printer out), a pure `interpret/1` command parser (`/connect /disconnect /beacon /monitor /help /quit`), config assembly, `beacon_frame/3`, monitor formatting |
| `Mix.Tasks.Flux.Client` | `mix flux.client --config … --call … [--host/--port/--serial/--speed/--monitor]` |

## 7. `flux_station` — the always-on daemon

The headless station a release runs as a service.

| Module | Role |
|--------|------|
| `FluxStation` | supervisor: brings up the channel chosen by `config.transport` (`KISS.TCP` auto-reconnect · `KISS.Serial` · `AXUDP` · `SixPack.Serial`) named `FluxStation.Channel` and, if `config.digipeat`, a `DigipeaterNode` named `FluxStation.Digipeater` |
| `FluxStation.Application` | starts the station from `:flux_station, :station` app env (set by `config/runtime.exs` from `FLUXNET_CONFIG`); empty in dev/test so nothing opens a channel |
| `Mix.Tasks.Flux.Station` | `mix flux.station --config …` — foreground runner for dev |

Packaged as the `mix release` **`fluxnet`**; service units for systemd/launchd/Windows live in
[`deploy/`](../deploy/) (config via `FLUXNET_CONFIG`, data via `FLUXNET_DATA`, graceful stop on SIGTERM).

## 7a. `flux_node` — the optional node/BBS personality

A separate OTP application (the FluxNet analogue of `FLXNOD32.DLL`): start it against a live channel +
router and the station becomes a connectable command node; omit it and the station is plain.

| Module | Role |
|--------|------|
| `FluxNode` | supervisor: starts MHeard + a session `DynamicSupervisor` + the Listener |
| `FluxNode.Listener` | **SSID-range demux**: watches the channel monitor; a SABM to our call within `[ssid_lo, ssid_hi]` spawns a session (connects to other SSIDs are left for other clients — how a node and a terminal coexist) |
| `FluxNode.Session` | per-user **command shell**: banner + `=>` prompt; `CONNECT` → `Router.resolve` → outbound link + **relay**; `FIND` → resolve else flood; INFO/NODES/USERS/MHEARD/HELP/BYE |
| `FluxNode.Listener` (FIND) | emits/answers/relays `FlexNet-Search` floods (`search/2`, `:search_neighbors`, TTL seen-set for loop prevention) |
| `FluxNode.Commands` | pure command parser + reply renderers (prefix-matched, as FlexNet) |
| `FluxNode.MHeard` | heard-stations list, persisted via `FluxCore.Store` (the `MH.FPR` analogue) |

## 8. Runtime process trees

**Interactive client** (`mix flux.client`):

```mermaid
graph TD
  main[CLI.main]
  main --> ch["KISS.TCP / Serial<br/>(channel)"]
  main --> pr["printer process<br/>renders {:flux,…} + monitor"]
  main --> sess[FluxClient.Session]
  sess --> link["FluxCore.L2.Link<br/>(gen_statem — the QSO)"]
```

**Station daemon** (release / `mix flux.station`):

```mermaid
graph TD
  app[FluxStation.Application] --> root[FluxStation.RootSupervisor]
  root --> st["FluxStation<br/>(one_for_one)"]
  st --> chan["FluxStation.Channel<br/>KISS.TCP{reconnect} / KISS.Serial"]
  st --> digi["FluxStation.Digipeater<br/>DigipeaterNode (if digipeat)"]
```

Plus the always-present `flux_core` tree for dynamically supervised links:

```mermaid
graph TD
  fapp[FluxCore.Application] --> fsup[FluxCore.Supervisor]
  fsup --> reg[FluxCore.Registry]
  fsup --> lsup["FluxCore.LinkSupervisor<br/>(DynamicSupervisor)"]
  lsup -.-> l1[L2.Link]
  lsup -.-> l2[L2.Link]
  lsup -.-> ln[…]
```

## 9. Data flow

**Transmit** (app → wire):
```mermaid
sequenceDiagram
  participant App as Session/CLI
  participant Link as L2.Link
  participant Ch as Channel (KISS)
  participant NIF as flux_native
  participant TNC as TNC / Direwolf
  App->>Link: send_data(bytes)
  Note over Link: enqueue · window · build I-frame (Frame.encode, no FCS)
  Link->>Ch: tx.(on-air bytes)
  Ch->>NIF: kiss_frame (FEND/FESC [+RMNC/SMACK CRC])
  NIF-->>Ch: KISS bytes
  Ch->>TNC: gen_tcp / circuits_uart
  Note over TNC: add FCS · key PTT → RF
```

**Receive** (wire → app):
```mermaid
sequenceDiagram
  participant TNC as TNC / Direwolf
  participant Ch as Channel (KISS)
  participant Mon as monitor subs
  participant Link as L2.Link
  participant App as owner (Session/CLI)
  TNC->>Ch: KISS bytes
  Note over Ch: KISS.deframe (de-escape · carry partial) · Frame.decode
  Ch->>Mon: {:ax25_monitor, frame}
  Ch->>Link: deliver(bytes)  [routed by {dest,src}]
  Note over Link: seq/ack · REJ/RNR · recovery
  Link->>App: {:l2, link, {:data, …}}
```

A **digipeater** consumes the same monitor stream: `DigipeaterNode` sees each decoded frame, and if we
are the next un-repeated hop, `Digipeater.repeat/2` marks the H-bit and re-sends via `send_frame`.

## 10. Native-code boundary (summary)

Rust is used only at the edges, chosen per component by *blocking + trust + crash-blast-radius*
(see [architecture.md](architecture.md) §6). Today: **NIFs** for the pure primitives (`flux_native`);
**pure Elixir / managed ports** for all channels (`gen_tcp`, `circuits_uart`); a **sidecar** is
reserved for the future Windows legacy-client compat shim and any DSP modem.

## 11. Status matrix

| Area | Module(s) | Status |
|------|-----------|--------|
| CRC / callsign / KISS primitives | `flux_native` | ✅ golden-vectored |
| AX.25 frame + address codec | `AX25.Frame`, `AX25.Address` | ✅ |
| L2 connected mode (+REJ/RNR/recovery/T3/adaptive T1) | `L2.Link` | ✅ |
| Digipeating (L2) + UI | `AX25.Digipeater`, `DigipeaterNode`, `Frame.ui` | ✅ |
| KISS transports (TCP+reconnect, serial) | `KISS.TCP`, `KISS.Serial` | ✅ (serial datapath shares TCP's, hardware-untested) |
| Config + persistence | `Config`, `Store` | ✅ |
| Interactive client | `flux_client` | ✅ |
| Always-on daemon + release + services | `flux_station`, `deploy/` | ✅ (Direwolf-verified) |
| **L3 routing** (distance-vector) | `L3.RouteTable/Router/Protocol/Neighbor/Relay` | ✅ engine + on-air neighbour exchange + relay (tested) |
| **Node/BBS personality** (optional app) | `flux_node` (`Listener/Session/Commands/MHeard`) | ✅ SSID-range demux, command shell, CONNECT→relay, FIND flood/relay, MHeard (tested) |
| L3 legacy wire-compat | `L3.Protocol.FlexNet` | ✅ bit-exact PID-`0xCE` inter-node grammar + `FIND`/`FlexNet-Search` frame; two nodes converge over a real link (tested) |
| FIND flood + node auto-start | `FluxNode.Listener`, `FluxStation` `[node]` | ✅ `FIND`/`FlexNet-Search` flood/answer/relay; node auto-starts (router + FlexNet neighbours + `FluxNode`) from a `[node]` config section (tested) |
| AXUDP/AXIP, 6PACK | `AXUDP`, `AXIP` (+ `flux_rawfd`), `SixPack` | ✅ (6PACK hardware-untested) |
| IP-over-AX | `FluxCore.IP`, `FluxChannel.IP.Gateway`, `flux_tun` | ◐ (see [compatibility.md](compatibility.md)) |
| Windows legacy-client compat sidecar | `sidecar/flux_flexapi`, `sidecar/flxapi32` | ◐ awaiting on-Windows validation |
| Hardware modems | `FluxChannel.AS296` + `flux_as296` (AS296 USB) | ◐ AS296; soundcard/parallel ⏳ planned |

## 12. Where to look

- Engine: `apps/flux_core/lib/flux_core/` (`l2/link.ex`, `ax25/{frame,address,digipeater}.ex`,
  `config.ex`, `store.ex`).
- Primitives: `apps/flux_native/{lib/flux_native.ex, native/flux_native/src/lib.rs}`.
- Transports: `apps/flux_channel/lib/flux_channel/` (`kiss.ex`, `kiss/{tcp,serial}.ex`,
  `digipeater_node.ex`, `loopback.ex`, `shared_bus.ex`, `bus_channel.ex`).
- Clients: `apps/flux_client/lib/…`, `apps/flux_station/lib/…`.
- Acceptance gate: `test/vectors/`. Live interop: `integration/direwolf/`. Service: `deploy/`.
