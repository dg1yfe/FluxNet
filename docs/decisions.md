# FluxNet decisions (ADR-style)

Concise records of the choices that shape FluxNet. Each: context, decision, consequences.

## FD-1 — Runtime & language: Elixir/OTP core + Rust edges
- **Context:** A packet stack is a soft-real-time, always-on system with many concurrent links, each a
  small state machine with timers — the workload the BEAM (Erlang VM) was designed for.
- **Decision:** Implement the engine in **Elixir on the BEAM** (`gen_statem` per link, supervision,
  hot upgrades). Use **Rust** only at native edges: NIFs for pure hot paths, sidecars for
  blocking/OS-resource/untrusted components (see FD-4).
- **Consequences:** concurrency/fault-tolerance/upgrade come from the runtime; the native surface is
  small. Deployment ships the BEAM (`mix release`); fine for a node/Pi (Nerves optional).

## FD-2 — Target platforms: Windows prime, Linux & macOS first-class
- **Context:** Packet radio's user base and the legacy-client compatibility value are on Windows; the
  engine must still be portable.
- **Decision:** **Windows is the prime target**, Linux and macOS first-class — all via the BEAM, user
  space only, no kernel driver. Service host: `erlsrv` (Windows) / systemd (Linux) / launchd (macOS).
- **Status (2026-08-10):** **GitHub Actions CI builds and runs the full test suite on `windows-latest`
  and `ubuntu-latest`** on every push (`.github/workflows/ci.yml`). The Windows leg is green — the Rust
  NIF compiles with **MSVC**, `circuits_uart` builds, and **335 of 340 tests pass** (the 5 excluded are
  the genuinely Unix-only AXIP raw-socket / `SCM_RIGHTS` fd-passing tests; AXIP is unavailable on
  Windows, the four other transports are not). Remaining Windows verification is on-metal and manual:
  a real serial-TNC session, and the `erlsrv` service install/start/stop.

## FD-3 — Own the AX.25 stack; interoperate on-air
- **Context:** OS-provided AX.25 (e.g. Linux `net/ax25`) is unmaintained and Linux-only.
- **Decision:** FluxNet implements **AX.25 L2 + L3 itself**, against the **public AX.25 spec**, with no
  dependency on any OS AX.25 stack. Success = **on-air/on-wire interoperability** with existing AX.25
  stations and networks, plus route/IP-table import/export for migration.
- **Scope tracking:** the concrete FlexNet-compatibility surface (what interoperates, at what level) is
  maintained in [`compatibility.md`](compatibility.md).

## FD-4 — Native-code boundary: NIF vs. sidecar, decided per component
- **Decision:** Isolate by *blocking + trust + crash-blast-radius*. **NIF** (`rustler`,
  `rustler_precompiled`) only for pure/short/non-blocking/trusted compute (CRC, callsign, framer);
  **dirty NIF** for heavy-but-trusted compute; **sidecar** for anything that blocks, owns OS
  resources, or handles untrusted input; **pure Elixir / managed port** for ordinary channels.
- **Consequences:** the fault-tolerance guarantee is preserved for untrusted paths; components can move
  along the isolation spectrum without changing the core.

## FD-5 — Windows legacy-client compatibility via an isolated sidecar
- **Context:** Legacy 32-bit clients speak a user-space shared-memory RPC to their kernel.
- **Decision:** Provide that contract (Windows only) as an **isolated Rust sidecar** bridging to the
  core over a local socket, so **unmodified legacy clients run on FluxNet**. A 64-bit core can serve
  32-bit clients (Windows named objects are bitness-agnostic; the record is a fixed-offset layout).
  Expressed strictly as an **interoperability contract** (FD-6).

## FD-6 — Clean-room boundary
- **Decision:** FluxNet contains **only original work + public-protocol facts** (open AX.25 spec;
  input→output vectors are facts). **No** proprietary source, binaries, or material derived from
  their code are included, now or in history. Interop details are re-expressed from public
  interoperability contracts and observed behaviour, never lifted from a prior implementation.
  Studies of the original stay outside this repository and are not cited here; a CI check
  (`scripts/check-clean-room.sh`) keeps their artifacts out of the tree.

## FD-7 — Golden vectors are the acceptance gate
- **Decision:** Bit-exact input→output vectors (`test/vectors/`) for the pure primitives and protocol
  behaviours are the acceptance criteria; Rust and Elixir suites must reproduce them exactly.

## FD-9 — License: BSD 3-Clause
- **Decision:** FluxNet is released under the **BSD 3-Clause License** (see `../LICENSE`). Permissive,
  GPL-compatible, and familiar in the amateur-radio / systems community; the non-endorsement clause
  suits a named project. Copyright holder currently "The FluxNet Authors" (substitutable).

## FD-10 — L3 routing: engine implemented
- **Status:** **Engine + on-air binding implemented (2026-08-09)** — the distance-vector routing
  engine (`FluxCore.L3.RouteTable`/`Route`/`Router`/`Protocol`) plus its on-air binding:
  `L3.Neighbor` runs the DV exchange over *real* connected L2 links (inter-node PID `0xCE`) — two nodes
  converge over the air — and `L3.Relay` splices a routed CONNECT (both verified over the loopback
  channel). The **node/BBS personality** is now implemented as a **separate, optional OTP application
  `flux_node`** (Listener/Session/Commands/MHeard): it answers connects to the node's SSID range with a
  command shell and relays routed `CONNECT`s — and, being its own app that nothing depends on, it can be
  omitted from a release to leave a plain station (the FluxNet analogue of installing FlexNet with or
  without `flxnod32.dll`). **Bit-exact legacy wire-compat is implemented** as the planned `Protocol`
  swap: `L3.Protocol.FlexNet` re-expresses the on-air PID-`0xCE` inter-node grammar (messages
  `0/1/2/3/4` + route entries `<call><ssid><maxssid><cost>`) as an interoperability contract, and
  `L3.Neighbor` selects it via `:protocol` — two nodes converge over a real link using it (tested). The
  **`FIND`/`FlexNet-Search` frame is complete**: the searched callsign rides in the AX.25 **DEST**
  address of a UI/PID-`0xF0` frame whose info is the bare 14-byte marker (verified from `flxnod32.dll`);
  `L3.Protocol.FlexNet.find_frame/3` builds it and `find_target/1` recovers the call. A search hit is
  answered as connected-mode text (no on-air reply frame). **Cost-compatibility** is also done: with
  `L3.Neighbor` `cost: :rtt`, each neighbour's per-hop base cost is seeded from the measured **L2 SRTT
  in 100 ms units** (as FlexNet computes it — verified in the node module), via `Link.srtt/1` +
  `Router.set_neighbor_cost/3`. **The `FIND` flood is wired into the node personality**: the `FIND <call>`
  command answers from the route table, else floods a `FlexNet-Search` toward the configured
  `:search_neighbors`; inbound searches the node can't reach are **relayed** onward, loop-prevented by a
  TTL seen-set (matching FlexNet: no on-air reply frame). **The node auto-starts from station config**:
  a `[node]` section makes `FluxStation` bring up an `L3.Router`, one `L3.Neighbor` per `neighbors`
  entry (FlexNet protocol + RTT cost), and `FluxNode` — all wired to the station channel. `flux_node` is
  referenced only at runtime, so a release that omits it stays a plain station (a warning if `[node]` is
  nonetheless set). **The node layer is now complete** end-to-end from config.
- **Context:** The L3 router / node layer corresponds to the original's node module. That reference has
  been studied **outside this repository**. The FlexNet routing model is now understood well enough
  to design a faithful, interoperable FluxNet router. Per the clean-room boundary (FD-6), only the
  **public on-air interoperability facts** are stated here; implementation internals are not.
- **The FlexNet routing model** (interoperability facts):
  - **Auto-router = distance-vector.** A node keeps a **permanent connected-mode link to each
    configured neighbour** and continuously exchanges its routing table with them as line-oriented
    ASCII messages over a **dedicated inter-node PID** (distinct from user/IP PIDs). The metric is an
    **RTT-derived cost that accumulates per hop**, with split-horizon and an adaptive poll interval.
  - **On-demand search.** A `FIND`-style query floods as a **UI (unproto) frame** carrying a search
    marker to a neighbour list; a node that owns/can-reach the destination answers "found via …".
  - **Volatile table.** The route table is **rebuilt live** and **not persisted** — only the
    heard-stations (MHeard) list is saved. A user CONNECT resolves the destination through the live
    table to a next-hop and **relays** (splices) the connection.
- **Design direction for FluxNet** (to be detailed in a future design doc):
  - A **`flux_core` router**: a `Router` GenServer owning a route table (ETS/agent), fed by
    per-neighbour link processes (reuse `L2.Link`) that run the distance-vector exchange; a `find/1`
    that emits the UI search; `connect_via/1` that resolves + relays through the existing L2/channel
    stack. Metric derived from the link's SRTT (already measured, FD-5/L2).
  - **Persistence**: routes stay ephemeral (matching the original); the **MHeard** list persists via
    `FluxCore.Store` (FD-11). No `.FPR` route file is needed.
  - **Interop**: match the on-air inter-node exchange + search frames so FluxNet routes with real
    FlexNet nodes. A **node/BBS personality** (answer incoming connects with a command prompt) is a
    natural sibling deliverable.
- **Independent of this:** AX.25 **digipeating** (L2 store-and-forward) is already implemented and
  stands on its own.

## FD-11 — Persistence: atomic JSON store + station config
- **Status:** Accepted (2026-08-09).
- **Decision:** FluxNet persists to a **data directory** (`$FLUXNET_DATA`, else `~/.fluxnet`) via
  `FluxCore.Store` — atomic write (temp + rename), JSON on disk (built-in `JSON`, no dep). Station
  identity/transport/timing live in a user-editable **TOML** config (`FluxCore.Config`, decode-only
  via the pure-Elixir `toml` dep). Scope now is **config + store only**; the store's first consumer
  will be the future route table (FD-10), and heard-station logs and similar tables use the same store
  as they are added.
- **Consequences:** state survives restarts; the persistence contract is fixed before routing needs it.

## FD-12 — AXIP privilege separation via an fd-passing helper
- **Status:** Accepted (2026-08-09).
- **Context:** The **AXIP** channel needs a raw IP socket (`AF_INET`/`SOCK_RAW`, protocol 93), whose
  creation the kernel gates on `CAP_NET_RAW` (Linux) or root (macOS/BSD). Opening it in-process would
  force the **whole BEAM — the entire FluxNet core — to run privileged**, a poor security posture for
  one optional channel.
- **Decision:** Apply the FD-4 sidecar policy to AXIP. A tiny standalone helper, **`flux_rawfd`**
  (Rust, `libc` only), is the **only** component that carries the privilege: it opens the raw socket
  and passes the file descriptor to the unprivileged core over a Unix-domain socket via **`SCM_RIGHTS`**,
  then exits. The core (`FluxChannel.RawFd`) receives the fd with `:socket.recvmsg/5` and wraps it with
  `:socket.open(Fd, %{domain: :inet, type: :raw, protocol: 93})`; using an already-open raw socket needs
  no privilege, so all AXIP I/O then runs unprivileged. `FluxChannel.AXIP` defaults to this
  (`socket_source: :helper`); `:direct` keeps the old in-process open for when the VM is already
  privileged. The privilege is granted to the helper binary at install (`setcap cap_net_raw+ep` on
  Linux, setuid root on macOS/BSD); `mix flux.rawfd` builds it into `priv/` and a `mix release` bundles it.
- **Verified (OTP 29; also passes on OTP 25.3, macOS):** `recvmsg` returns the `SCM_RIGHTS` control
  message as `%{level: :socket, type: :rights, data: binary}` — the fd is **not** pre-decoded; `RawFd`
  reads it from the raw `data` as `<<fd::native-32, _::binary>>` (`raw_fd.ex`, `extract_fd/1`).
  `:socket.open(Fd, …)` then wraps the *same* live kernel socket, and `recvfrom` works from the
  receiver process. Tested end-to-end against the real helper (`--udp` mode, unprivileged).
- **Consequences:** the FluxNet core never needs elevation for AXIP; the privileged surface is ~150
  lines of auditable, dependency-light Rust that runs briefly and exits. The same pattern generalises to
  any future privileged resource (e.g. an IP-over-AX TUN device).

## FD-8 — MVP: KISS-first vertical slice
- **Decision:** First deliverable is one real connected-mode QSO end-to-end over KISS (serial + TCP):
  primitives → KISS channel → minimal L2 `gen_statem` → CLI client, gated on the vectors. Then L3,
  more channels, IP-over-AX, the Windows compat sidecar, and hardware.

## FD-13 — Target: FlexNet/32's complete feature set
- **Status:** Accepted (2026-11-05).
- **Context:** FluxNet set out as a compatible replacement for FlexNet (FD-3, FD-6). Running the
  original against FluxNet showed that FlexNet's per-port operating modes are real, working on-air
  features, not leftovers:
  - a port can act as a **DAMA master**, polling its connected stations in turn;
  - a port can **refuse a DAMA master**;
  - a port can **share one transmitter with other ports**, taking turns;
  - a port can have its **transmitter switched off** while it keeps receiving.

  A station that lacks these cannot fully replace a FlexNet installation.
- **Decision:** FluxNet targets **FlexNet/32's complete feature set**, not a subset. Specifically:
  - **DAMA master** and **DAMA-slave** behaviour;
  - the port operating modes **TX off**, **refuse a DAMA master** and **shared transmitter**,
    configurable per port;
  - **IP over AX.25 on all supported platforms** (Windows, Linux, macOS);
  - **node / L3 parity** with FlexNet's node and routing behaviour;
  - any further FlexNet feature once its observable behaviour is established.
- **Consequences:**
  - Each feature is specified from **observable on-air / on-wire behaviour** and is accepted only
    after it has been verified against the original (FD-7). Behaviour that has not been established
    yet (for example, exactly when a polled DAMA slave may transmit) is measured first, never guessed.
  - The clean-room boundary (FD-6) is unchanged.
  - The [compatibility matrix](compatibility.md) lists these features as ⏳ Planned until they pass
    that verification, and the roadmap is [architecture.md](architecture.md) §10.

## FD-14 — IP over AX.25: deliberate deviations, restorable with `flexnet_identical`
- **Status:** Accepted (2026-11-06).
- **Context:** FluxNet's IP over AX.25 follows FlexNet/32's behaviour (FD-13). Two of the
  original's behaviours, though, harm the shared channel or the TCP connections that use it:
  - After a failed connect, or one the peer refused with DM, the original connects again on its
    next service pass (tens of milliseconds) for as long as datagrams wait for that station (up to
    59 s). A station that answers with DM at once gets a new connect after every round trip.
  - On connected-mode links the original suppresses TCP segments it takes for duplicates: within
    45 s of the last segment it passed on for that connection, a segment with a lower sequence
    number, or with the same flags, sequence number, acknowledgement number (with ACK) and urgent
    pointer (with URG) and an IP length not above the last one, is dropped without being sent.
    That also drops TCP's duplicate ACKs and window updates, holds back retransmissions, and stalls
    a connection for up to 45 s when its sequence numbers wrap.
- **Decision:**
  - FluxNet paces reconnects to at most one attempt per T1 (the link timing), with one attempt at a
    time, and passes every TCP segment on. These are FluxNet's defaults.
  - `[ip] flexnet_identical = true` (default `false`) restores the original's behaviour for both:
    the unpaced reconnect and the duplicate drop. The same switch also restores most of the
    original's other non-standard IP behaviours (one exception follows): an MTU of 1500 toward the host with Don't-Fragment cleared on
    the host's datagrams that carry only that flag, and all IP options copied into every fragment.
  - The host side's MTU is **576** by default, the RFC 791 minimum every host accepts (and the
    smallest Windows allows on an adapter); FluxNet fragments (UI) or segments (`0x08`, links)
    for the 256-byte AX.25 frames. The original presents 1500, which `flexnet_identical` keeps.
  - **Not restored, even with `flexnet_identical`:** FluxNet sends the ICMP errors it addresses to
    the host with the offending datagram's destination as their source address. The original sends
    these from the station's own address, the address the host itself uses, and the host discards a
    packet that claims its own address as source (a "martian"). Copying that would only make the
    errors (and path-MTU discovery) fail.
- **Consequences:** By default FluxNet is courteous on air and transparent to TCP, and it differs
  from the original only in these documented points. `flexnet_identical` restores all of them
  except the ICMP source address above. A station that must behave exactly like
  FlexNet/32 (for example to compare the two side by side) sets `flexnet_identical`, with the TCP
  consequences above. The [user manual](user-manual.md) §5.7 and the
  [compatibility matrix](compatibility.md) refer here.

## FD-15 — IP forwarding: FlexNet/32's decision, with a scope, a loop guard and polite ICMP
- **Status:** Accepted (2026-11-11).
- **Context:** FlexNet/32 forwards IP received over the radio when forwarding is switched on: TTL
  down by one, ICMP 11/0 at the end of the TTL, the route table picks the next station, ICMP 3/4
  for DF on a UI route. Some of its rules harm the network: it forwards every destination in
  44.0.0.0/8 (part of which is no longer AMPRNet); it sends a datagram back to the station it came
  from; its ICMP errors are not rate-limited and go about any source; a datagram with no route waits
  59 s and vanishes without an error; and a station with a configured ("permanent") route can use
  the host as a gateway even with forwarding off. An older version also forwarded broadcast
  destinations and answered every foreign datagram with ICMP 3/1 while forwarding was off.
- **Decision:** FluxNet implements FlexNet/32's forwarding decision, with these deviations:
  - `forwarding` is a config switch, default off.
  - Only destinations inside a configurable scope, `[[ip.routed]]` (default 44.0.0.0/9 and
    44.128.0.0/10, the learn table's defaults), are forwarded.
  - The permanent-sender hand-off is a separate option, `deliver_from_permanent`, default off, and
    applies to permanent routes only (`[[ip.route]] kind = "permanent"`, the default), never to
    manual or learned ones.
  - Loop guard: a next hop equal to the arriving neighbour (port and callsign) drops the datagram
    with ICMP 3/1. `flexnet_identical` restores the original (TTL only, sent back).
  - ICMP errors are rate-limited per destination (token bucket, `icmp_rate` 1/s, `icmp_burst` 3;
    0 = no limit, the `flexnet_identical` default) and are never sent about a zero, loopback,
    multicast or broadcast source or to a multicast or broadcast destination (`flexnet_identical`
    lifts that filter too). Their source address toward the host follows FD-14 and is not
    restored.
  - After `vc_queue` (59 s) without any route, ICMP 3/1 goes to the sender (silent with
    `flexnet_identical`).
  - Not copied: forwarding broadcast destinations, ICMP 3/1 for foreign datagrams while forwarding
    is off, and the original's loss of the buffer of each TTL-expired datagram.
  - ARP replies carry the requester's callsign as the target hardware address, where the original
    leaves its buffer's old bytes; with `flexnet_identical`, zeros (garbage is never copied).
  - `host_source_check` (default on): only the host's own addresses go from the TUN onto the
    radio, others are dropped and counted; the original sends any source, and
    `flexnet_identical` turns the check off.
- **Consequences:** Forwarding stays inside AMPRNet space by default, cannot loop between two
  neighbours, and tells senders about dead ends at a bounded rate. The [user manual](user-manual.md)
  §5.7 documents the switches; the [compatibility matrix](compatibility.md) refers here.


## FD-16 — Host-side TUN backends for IP over AX.25
- **Status:** Accepted (2026-11-12).
- **Context:** IP over AX.25 (FD-13, FD-14) needs a virtual IP interface on the host. Creating or
  configuring one needs privileges on every platform, and the FluxNet core must stay unprivileged
  (FD-4, FD-12).
- **Decision:** one `flux_tun` sidecar with one layer-3 backend per platform. The core sees the same
  IP packets everywhere.
  - **Linux:** FluxNet's own TUN device. A **persistent** device is created at install, owned by the
    station's user, with address, MTU and routes set there. The station attaches to it at run time
    without root.
  - **macOS:** a `utun` device, which only root can create. A small **root-owned setuid helper**
    creates it, sets address, MTU and routes, hands it to the station and exits. The helper reads its
    settings only from `/etc/fluxnet/tun.conf` (root-owned, writable by root only), so whoever may
    run it cannot route anything else into the device.
  - **Windows:** a **Wintun** adapter, created by the **Windows service only** (it runs as SYSTEM;
    creating adapters needs that). The official signed `wintun.dll` is shipped with its licence.
  - **MTU 576 on all platforms**: the RFC 791 minimum every host accepts and the smallest Windows
    allows. FluxNet fragments or segments for the 256-byte AX.25 frames (FD-14).
- **Consequences:** IP over AX.25 works on all three platforms with the core unprivileged. On Linux
  and macOS the device and its routes are an install-time step. On Windows it works only when
  FluxNet runs as the service. The [user manual](user-manual.md) §5.7 has the setup.

## FD-17 — Port mode letters (DAMA: FD-20)
- **Status:** Accepted (2026-11-12).
- **Context:** FlexNet gives each port a 16-bit mode word, set and shown as letters (`FSET mode`,
  `set_chmode` / `get_chmode`). Some letters change on-air behaviour (TX off, port off, shared
  transmitter turns, refusing a DAMA master, full duplex, RMNC CRC); others have no effect in a
  host stack. The DAMA master (`m`) needs a poll machine whose behaviour is not yet fully known.
- **Decision:** FluxNet keeps the word per port (`[[port]] port_mode = "<letters>"`, the API's
  `set_chmode` / `get_chmode`) and implements `x`, `-`, `s`, `u`, `d` and `c`. `m` is stored and
  shown but has no effect, with a warning, until its behaviour is established; `p`, `a`, `y`, `t`,
  `r`, `z` are stored and shown only. Without `u` FlexNet makes a link polled by a DAMA master a
  DAMA-slave link; FluxNet has no DAMA slave yet and keeps the link as it is.
- **Update (2026-11-12):** `m` and the DAMA slave are implemented ([FD-20](#fd-20--dama-master-and-slave-as-flexnet32s-kernel)); `m` no longer warns.
- **Consequences:** The key is `port_mode` (AS296 ports already use `mode` for the modem mode).
  `duplex = true` and `crc = "rmnc"` set `d` and `c` too, and either way turns them on.
  The [user manual](user-manual.md) §5.6.1 lists the letters; the
  [compatibility matrix](compatibility.md) has their status.

## FD-18 — WA8DED host mode for terminal programs
- **Status:** Accepted (2026-11-12).
- **Context:** Terminal programs such as TNT drive a TNC running TheFirmware (TF) in WA8DED host
  mode (`JHOST1`) over a serial line. FluxNet has the AX.25 stack such a TNC provides; giving it
  a host-mode side lets these programs use FluxNet's ports. It is not part of FlexNet/32. The
  behaviour comes from a spec of TF 2.7b's host mode (observed and public material); no code
  from TF, TFKISS or TNT.
- **Decision:** A separate app, `flux_hostmode`, started by the station for each `[[hostmode]]`
  entry, bound to one FluxNet port. Transports: TCP on every OS (one client at a time, default
  127.0.0.1) and a pseudo-tty on macOS and Linux, created by a small native sidecar
  (`flux_pty`) and published under a stable symlink path. Windows: TCP only; virtual COM ports
  (com0com) and DOSBox's nullmodem are documented, not built. Channels 1..n (default 10) are L2
  links on the port; channel 0 is unproto, the monitor and status. Every new TCP connection and
  every new open of the pty starts a fresh session in terminal mode. `QRES` resets that session
  only (its links disconnected, its settings back to defaults, terminal mode), never the
  station. Frames are parsed strictly by length, with no timeout. The own call defaults to the
  station's `mycall`. `F` and `N` set the T1 and N2 of the links host mode opens; the other TF
  parameters are stored and reported only.
- **Consequences:** The program's channel count (TNT: `tnc_channels`) must equal `channels`. A
  node or the FlexNet-API shim on the same call compete for incoming connects; host mode wants
  its own SSID. A pty starts cooked and macOS resets it on every first open, so the program must
  set the line raw (serial programs do; TNT does, measured). The [user manual](user-manual.md) §6.5 has the setup;
  the [compatibility matrix](compatibility.md) its status: compared with TF 2.7b and run with TNT
  1.9.2, byte-identical apart from the listed non-deviations (the `K` clock per session, a fixed
  `@B`). The ` [DAMA]` monitor tag appears for marked frames since FD-20.

## FD-19 — IP routes changed at runtime win over station.toml until reset
- **Status:** Accepted (2026-11-12).
- **Context:** FlexNet/32 edits its IP route table while it runs and keeps it in its own files.
  FluxNet's routes come from `[[ip.route]]` in `station.toml`, which the station only reads.
  Routes changed at runtime (the console, the API) have to outlive a restart without the
  station rewriting the user's TOML file.
- **Decision:** Runtime changes are an overlay kept in the data directory
  (`FluxCore.IP.RouteStore`, `ip-routes.json`, FD-11): the routes put and the `station.toml`
  destinations deleted. On start the table is `station.toml`'s routes with the deletions and
  then the puts applied, so for a destination it covers the runtime change wins, and a
  destination it does not cover comes from the file. A reset drops the overlay. Learned
  entries are not stored. Changes are checked by the config parser's own route validation.
- **Consequences:** Editing `station.toml` does not override a runtime change for the same
  destination. The console shows each route's origin (`config`, `runtime`, `learned`) and offers
  the reset. The measured vectors where a default route appears while datagrams wait (F7) are
  now replayed.

## FD-20 — DAMA master and slave, as FlexNet/32's kernel
- **Status:** Accepted (2026-11-12); revised the same day from the measurements of both
  FlexNet/32 builds (27 vectors, `test/vectors/dama-vectors.json`).
- **Context:** FlexNet/32 can run a port as a DAMA master (`m`) and makes a port a DAMA slave
  when a connected station polls as one (unless `u`). A first spec came from the original's
  logic; the measurements changed the window, the poll pacing, the slave opening and exit, and
  the disconnect of a held link.
- **Decision:**
  - One `FluxChannel.Dama` per channel, behind `FluxChannel.PortMode`, which every transport
    already uses to send and to hand frames to links. It marks a master port's frames, runs the
    poll scheduler, holds the master's commands for up to 10 ticks after a poll (an F lifts
    it), lets UI frames out just after the next poll, and gates a slave port (an opening that
    ends 1 tick after its first frame, the ≈ 2 s exit). The links get their port's DAMA role
    with each received frame (`L2.Link.deliver/3`): the adaptive window (2, +1 up to 7 when
    everything is acknowledged), bursts with P on the last frame, T1 = scale / 16 × 128 + 900
    ticks started at a poll and stopped by any frame, the silent drop, the slave's DISC-less
    disconnect with DM F to later polls.
  - The scheduler follows the original's rules, tick-exact; no fitted value remains:
    - a selection countdown per link (12, −3 per link passed, due below the credit; a new
      link starts at 0), which polls a link every 1st to 5th pass by credit as measured;
    - a pass starts at the link after the last polled one (L), which is skipped; the first due
      link is selected, becomes L, and its poll leaves on the next tick;
    - a pass that reaches the end of the list selects nobody: it forgets L, lifts the
      post-poll TX block and re-arms the timer; the following pass starts at the head. With one
      link every poll is followed by one empty pass, which gives the measured 5 extra ticks per
      poll (formerly a fitted constant);
    - the pass timer is 6 ticks at a selection and again when the poll leaves, 6 + scale × 10
      / 512 after an empty pass, and zeroed by any response with F (a UA too), whose pass runs
      on the next tick, never on the arrival tick; a timer set to v during tick t runs its pass
      on tick t + v. Single link, scale 0: unanswered every 37 ticks, F at once 32, the decay
      after data 8 / 14 / 20 / 26 / 32, the first poll 2 ticks after a UA.
    - _Inferred_ (vector D7): a link that sends a poll of its own (its I-frames right after the
      station's) becomes L, and a poll already selected for it is dropped.
    - The master's T1 is kept in the same ticks.
  - Times are ticks (`FluxCore.Dama`; 100 ms from a timer, or driven from outside: the vector
    test runs on a simulated clock); every constant is in that module.
  - `scale` is the port's configured channel-access scale, halved only for a port configured
    duplex (`d`); there is no special value for UDP, whose scale is 0 (6-tick passes, T1 90 s).
  - The original's behaviour is followed where FluxNet might choose otherwise (the 2 s slave
    exit, not the 240 s of some DAMA references). A safety deviation on air would be proposed
    to the user first, not built.
  - Open points take the conservative reading, marked provisional: digipeated frames are not
    marked; the slave's disconnect (no DISC, DM F) is replicated as observed.
  - The host-mode monitor shows ` [DAMA]` for marked frames (`Frame.dama`).
- **Consequences:**
  - 22 of the 27 measured vectors replay (`FluxChannel.DamaVectorsTest`); 5 are listed
    deviations with their reasons (the compatibility matrix).
  - A slave port drops held RR/RNR/REJ responses when an opening's answer goes out (the answer
    carries the newer N(R)); held I-frames do not occur, as slave links send them only while
    they handle a poll.
  - On channel-access ports a DAMA burst skips the CSMA backoff; the master's scheduler stands
    still while the channel is busy.
  - `*** too many polls` (port `m` + `u`) is code-only: answers leave at once, so it cannot be
    triggered, as on the original.
  - User manual §5.6.1; compatibility rows for `m` and the slave.

## FD-21 — Node and digipeater across several ports
- **Status:** Accepted (2026-12-27); the digipeating port rule is **provisional**.
- **Context:** A station with several ports (radio and internet links) has to work across them: the
  node's onward connects, FIND, the digipeater, and links to partners with changing addresses.
- **Decision:**
  - **Onward connect**, as FlexNet: the source is the user's callsign, the node's call a digipeater
    already passed (`USER > TARGET via NODE*`; `NODE*, NEIGHBOUR` through a routing neighbour). The
    user's inbound digipeaters are not carried on. `FluxChannel.Claims` records these links: only
    frames that reached our hop go to them, the digipeater leaves connected-mode answers alone, a DAMA
    master still marks what they send, and the same user gets one connect per target.
  - **One lookup** (`FluxCore.Reach`) for the node: static route, routing table, stations heard
    directly with their port (`FluxCore.PortHeard`, in memory only, no ageing). Heard through a
    digipeater is not reachable directly.
  - **Static routes** (`[[route]]`) are local: never advertised, not used to answer a neighbour's
    search.
  - **FIND** goes to each neighbour on its own port.
  - **Routing link or user**: a connect from a configured neighbour, on its port, to the node call
    (SSID included) belongs to the routing link; any other connect to the node's SSIDs is a user. The
    link is the one link between the two node calls, so connects that cross end up as one (both
    answer UA). Ten lines in a row that are no command end a user session.
  - **Cross-port digipeating** (`DigipeaterNode.out_port/4`, provisional: FlexNet's rule is not
    confirmed): another port only if the next station is reached **directly** there (static route
    without `via`, or heard there), has not been heard directly on the receiving port, and both ports
    digipeat; otherwise the receiving port. The routing table is not used: the frame does not name the
    neighbour, so nobody there would repeat it. One port per frame, path unchanged.
  - **The node call as digipeater** (permission rule superseded by FD-22). Neighbours use
    the node call as the next digipeater for connects routed through this station.
  - **AXUDP names** are looked up again every `peer_refresh` seconds (300), a name without an address
    every 30 s; lookups run outside the channel process, a failure keeps the last address.
- **Consequences:** a target behind a node now sees the user's call, so anything that expected the
  node's call there has to be adjusted. AXIP peer names are still resolved at start only.

## FD-22 — Frame preservation and permission to repeat

The station operator chooses which ports may repeat third-party frames. The node-call
exception in FD-21 could put traffic from an internet link onto a radio without the
operator enabling the digipeater. The following cases supersede that exception.
They describe FluxNet policy. Full node interoperability remains unverified.

Assume N0AAA on port 0, N0BBB heard directly on port 1 only, and an unrelated peer
on port 2. The station call is N0DIG and the node call is N0NOD. A star marks a
repeated hop. Each case starts with no connection between the end stations.

1. Both ports enabled. For N0AAA to N0BBB via N0DIG on port 0, repeat once on
   port 1 via N0DIG*. Preserve the control and all following bytes, including
   FRMR information, SREJ, SABME, XID and TEST. Forwarding a control does not
   imply that the local link layer implements it. Send nothing on ports 0 and 2.
2. With the same settings, a SABM via N0NOD takes the same path via N0NOD*.
   The answer from N0BBB via N0NOD on port 1 goes to N0AAA on port 0 via N0NOD*.
   An ordinary UI via N0NOD alone is ignored unless that is also the station call.
3. If port 0 has digipeating disabled, repeat neither kind of traffic received there.
   If only port 1 is disabled, never repeat on port 1. An enabled input may still
   repeat on its own port under the direct-reach rule in FD-21.
4. An unanswered or unrecognised frame must leave the repeater running. If the
   incoming frame cannot be decoded, do not repeat it or respond. There are no
   probes, retries, or periodic frames from the repeater itself.
5. Local sessions and their explicit CONNECT commands remain independent of
   digipeating. Do not repeat replies belonging to an onward link.

## FD-23 — Opting into node port SSIDs

Existing stations keep FD-22 until at least one `[[port]]` has a `node_ssid` in
the configured node range. Reject invalid assignments at load time. With an
assignment, the node call uses the following rules. A distinct station call
continues to use FD-22. These are acceptance cases for local testing.
They do not establish interoperability on air.

Assume N0NODE serves SSIDs 0 through 3. Ports 0, 1 and 2 have matching SSIDs
and allow repeating. A star means the hop has been passed.

1. Port 1 hears N0AAA > TEST via N0NODE. Send one copy on port 0 via
   N0NODE-1*. Via N0NODE-2 use port 2. Via N0NODE-3 stay silent. If port 2
   forbids repeating, never substitute port 1 for it. Never send a frame
   from an input that forbids repeating. This also applies to numeric hops.
2. On port 1, via N0NODE,2,N0DIG send on port 2 via N0NODE-1*,N0DIG.
   If TEST is heard directly on port 2, prefer that port to addressed SSID
   0. Prefer the exact SSID to a more recent different SSID of the same call.
   An explicitly configured static route still wins over learned routes.
3. For N0RTE routed through N0NBR on port 2, send on 2 via N0NODE-1*,N0NBR.
   If N0NBR requires N0MID, insert N0MID before N0NBR. Drop paths over eight
   digipeaters. Do not send a frame from a routed previous station unless it
   is a neighbour on the receiving port. With no input SSID, allow neighbours
   and, with mode y, frames direct from the source.
4. For a SABM from N0AAA to TEST via N0OLD*,N0NODE-2,N0NEW, open a separate
   link on 2 via N0OLD*,N0NODE-1*,N0NEW. Only after target UA answer on 1 as
   TEST > N0AAA via N0NEW*,N0NODE-2*,N0OLD. Relay a refusal as DM. On silence
   abandon the attempt after about four seconds without answering or retrying.
   Once connected, acknowledge and retry each leg independently. Disconnect
   the other leg when one closes. UI traffic has no automatic retries.
5. A user logged into N0NODE-2 via N0OLD* on port 1 sends CONNECT TEST.
   With no better route send the user's SABM on 2 via N0OLD*,N0NODE-1*.
   Without a port for SSID 2 or another route, report can't route and send
   no SABM. CONNECT is independent of permission to repeat third-party frames.

## FD-24 — Connected neighbours and automatic discovery

Use the negotiated neighbour protocol when a station opts into node port SSIDs
(FD-23). Older configurations keep the simple list exchange. Compression stays
off. A new node must not offer a capability it cannot receive. The following
cases describe plain AX.25 with ports 0, 1 and 2, local N0NODE serving 0–3,
and an unrelated observer on port 0. Check each transfer on the named port.

1. With N0PEER configured on port 2, open from N0NODE on 2. After UA, wait for
   the peer's PID CE hello. Answer with a hello carrying upper SSID 3. Never
   send an unsolicited route list on UA. On incoming setup answer UA and
   send hello first. After negotiation, probe with a 201-byte message
   beginning with 2, then 199 spaces and CR. The initiating side waits
   five seconds. Reply to a probe with 1, the mean in 100 ms units and CR.
2. The lower address can offer changes first. Its partner requests a turn
   with `3+` and CR. A minus suffix on a type 3 frame grants the turn.
   Learn a route to N0DST-1 through -3 via N0PEER at cost 20 and a second
   one at 27 on port 1. Send N0DST-2 via N0PEER on 2. On withdrawal use
   port 1. Do not send the winning route back to its source.
3. With mode `a` on port 2 only, at scale zero send a UI from N0NODE to
   FLXNET with PID CE, no poll, path or information after about 2.1 s and
   then every 10.1 s. The interval increases with the port timing scale.
   Ignore announcements on ports 0 and 1.
4. After the first announcement, hearing a new N0PEER on 2 prompts one
   immediate announcement on 2 and a SABM from N0NODE. Hearing it again
   refreshes the entry without a further announcement. With N0AAA instead,
   wait for that lower address to call. The routing link gets no user banner.
   A setup without progress loses one of three chances every 60 s.

Two timing choices still need measurements. FluxNet gives a short batch up
to one second to collect more entries. To relinquish a turn it counts visits
in whole scans, so the final scan can pass the table size plus ten. When more
than one advertised range covers an SSID without an exact match, FluxNet
chooses the cheapest route and breaks ties by destination. The discovery
responder always uses the lowest local SSID, including before its first
scheduled announcement. These choices remain provisional.

## FD-25 — Conversation channels and session inactivity

The port-SSID node profile also enables numbered conversation channels.
Existing configurations without port SSIDs keep their established command
grammar. A single service maintains user order, membership, private destinations
and output buffering across all ports. The user's existing AX.25 link carries
the result. The optional nonnegative `[node] idle_minutes` counts recurring
minute boundaries, resets the count on user input and defaults to zero.

Acceptance cases use N0AAAA on port 1, N0BBBB on port 2 and N0CCCC on port 3.

1. N0AAAA enters a channel after bare CONNECT. The roster includes all three
   users. After channel selection and another user's join, the sender and
   unrelated channel receive no public echo. The remaining participant
   receives the padded callsign, join notice and message.
2. Private text reaches a matching user across ports and channels. A recipient
   choosing a channel receives the text without another prompt. A recipient
   at the command prompt gets the prompt again. An SSID supplied explicitly
   restricts the match.
3. Slash-q returns to the command prompt with the link intact and announces
   Logoff. Unexpected destruction of the user link removes the session and
   announces Link failed.
4. With a two-minute inactivity limit, send user input between minute ticks.
   The next tick leaves the link up. A second tick without input queues the
   timeout message and disconnects after acknowledgement.

FluxNet uses a two-second partial-buffer timer and flushes at 256 accumulated
bytes or on an explicit response. Buffer capacity, allocation failures,
congestion and exact tick phase still need measurements. Congested recipient
queues do not yet defer the sender's public message. The inactivity limit
currently applies to every node session, since there is no privileged login.
If the conversation service crashes, its existing sessions disconnect so
reconnecting users register into the new roster.

## FD-26 — Measured port-SSID command responses

The port-SSID profile uses the measured command prompt `=>` without a
trailing space. A fast onward connection emits no setup progress line,
then sends a leading CR and the connected or busy message on the existing
user link. On target DISC the user receives the reconnect notice naming
the node's addressed SSID and returns to the prompt. After about two
seconds of unresolved setup, send `link setup...` without CR. The pending
progress timer belongs to that specific outbound link. A late timer must
do nothing after resolution or close.

Measured example with N0USR connected to N0NODE-2 on port 1 via N0DIGI:

1. `CONNECT N0TWO` sends SABM on port 2 via N0DIGI*,N0NODE-1*. The caller
   gets its own RR. Quick DM produces `\r*** busy from N0TWO\r=>` on port 1.
2. Quick UA produces `\r*** connected to N0TWO\r`. A later target DISC
   receives UA on port 2 and `\r*** reconnected to N0NODE-2\r=>` appears on
   port 1. The caller retains its link.
3. If setup is still unresolved after two seconds, send the progress text.
   At the local L2 retry limit, return `\r*** failure with N0TWO\r=>`.
   The exact final-timeout behaviour still requires a counterpart test.

The identification banner remains FluxNet's own. The established command
grammar and prompt of stations without port SSIDs remain available. The
observed retry intervals of the live 2002 node increase with each unanswered
attempt. FluxNet retains the existing L2 retry policy for now. Termination
by DM after a successful connection still needs a separate measurement.

## FD-27 — Guard the initial dial of an automatically discovered neighbour

A new mode-a routing neighbour can send its announcement before its routing
link is ready to accept a SABM. On local AXUDP, an immediate discovery
response and SABM caused a live 2002 node to answer as an ordinary user
with PID F0. With a 250 ms test-transport delay before the SABM, the first
link negotiated PID CE. This is a practical interoperability margin,
and the exact minimum required by every counterpart is unknown.

- Register and attach the newly discovered peer immediately. Respond to
  the announcement on its own port as before. If the local address sorts
  lower, wait at least 250 ms before the first SABM.
- Accept incoming SABM during that interval. If an incoming connection
  succeeds, the pending outgoing attempt must do nothing.
- Leave configured-peer startup, passive discovery and later retry
  intervals as they were.

The peer's regular tick enforces the earliest dial time. The actual
delay can exceed 250 ms by a tick or the scheduler's latency. In a fresh
2002-node AXUDP test with the guard implemented in FluxNet and no external
delay, the first outgoing SABM followed its discovery response by about
303 ms and received UA and PID CE hello. The subsequent route
advertisement, joined connection and withdrawal succeeded. A second live
run advertised an alternate route through a second peer. After the preferred
route was withdrawn, the original used the new cost and the alternate port.
With both candidates withdrawn it used the addressed-SSID fallback.

## FD-28 — One `[[port]]` per radio of a TNC; the ports share its line

A TNC can serve several radios on one serial line or TCP connection, numbered in
KISS (the high nibble of the command byte, 0..15) and in 6PACK (0..7). A port is
one radio: it has its own routes, monitor, mode letters, channel access and
digipeater. So the channel is a key of the port (`channel`, default 0), and
ports naming the same serial device or TCP host and port are radios of one TNC.

Behaviour, n being a port's channel (the tests name these cases by number,
`radio_channel_test.exs`):

1. KISS without CRC: a frame sent on the port has command byte `n * 16`.
2. Channel 12: that byte is FEND and goes over the line escaped, both ways.
3. SMACK, n = 0..7: command byte `0x80 + n * 16`, CRC over byte and frame.
4. RMNC CRC, n = 0: command byte `0x20`.
5. 6PACK, n = 0..7: priority byte `0xA0 + n`, packet start `0x40 + n`.
6. A received data frame of channel n reaches the port with channel n only.
7. A data frame of a channel without a port is ignored and counted.
8. A KISS command frame from the TNC is ignored.
9. A 6PACK priority byte of channel n changes DCD, RX and TX state of port n only.
10. What a station heard on channel n is answered goes out on channel n.
11. Same device (Linux, macOS: the path the name opens, so `ttyUSB0` is
    `/dev/ttyUSB0`, symbolic links followed; Windows: COM names in any case) or
    TCP host and port (`localhost` = `127.0.0.1`), different channels: one open
    device or connection.
12. The same channel twice on one line: the later entry is skipped.
13. Another type, speed or CRC on one line: the later entry is skipped. Which
    of the two is right cannot be known; the warning names both entries, the
    setting and its two values.
14. A channel the type or CRC cannot express: the entry is skipped.
15. On a shared line each write is one whole packet.
16. A lost line takes all its ports down; they come back together.
17. 6PACK: the address assignment runs once per line; a TNC that answers again
    after silence resets the modem state of all its ports.
18. A crashed port attaches again while the others go on; after a crash of the
    line process the ports attach to the new one.

A skipped entry, and each route naming it, is logged as a warning; the station
runs with the rest, or without any channel if none is left.

Choices:

- **RMNC is limited to channel 0.** Its mark, command byte `0x20`, is also the
  data byte of channel 2. How a TNC combines the mark with another channel is
  not established here, so FluxNet refuses the combination instead of guessing.
- **SMACK is limited to 0..7**, as the mark is the command byte's top bit.
- **A shared line has an owner process** (`FluxChannel.Line`) that is the only
  writer and hands each port the bytes of its channel. A port alone on its
  device opens it itself, as before.
- **The FlexNet config import is unchanged**: it writes `channel: 0` for 6PACK
  and no channel for KISS. Which TNC channel a further radio of an imported
  entry has is not established, so it is added by hand.

Tested with simulated TNCs; not confirmed on a TNC with several radios.

## FD-29 — Default TX delay of a 6PACK port

- **Context:** A 6PACK port without `txd` sent 0. In a measurement with TNC
  firmware the data then started about 14 ms after PTT, so a receiver that needs
  10 to 30 ms to settle loses short frames (SABM, UA, RR). `txd` is also the
  channel-access slot, so 0 removed the random backoff as well. The first
  defaults went by the bit rate (25, 16 from 4800, 12 from 9600, as on AS296).
  One field report then said that on a real radio at 9600 bit/s `txd = 10` was
  too short for the receiver and 25 worked. 12 is probably too short there as
  well; the exact limit is not known.
- **Decision:** an unset `txd` is 25 (250 ms) at every bit rate
  (`FluxCore.Config.sixpack_txd/0`). This is FluxNet's choice, not a FlexNet
  6PACK default. A `txd` that is set, 0 included, is used as it is. AS296 ports
  keep `as296.dll`'s defaults. The FlexNet config import keeps a stored TX delay
  and leaves a missing one unset.
- **Consequences:** a radio that manages with less is keyed longer than needed:
  set `txd` there. Channel access waits longer with the larger slot (half
  duplex: 1 to 4 slots after an own burst; duplex: 2 slots + 100 ms). `baud`
  no longer has a say in the TX delay; it still sizes channel access's base
  wait, and is also read under `[transport]`. KISS ports have no TX delay of
  their own and keep slot 0; this decision does not change them. Apart from the
  one report, not verified on radio.

## FD-30 — Node links under faults and load

- **Context:** A review of the port-SSID node found links that never came back,
  acknowledged data that was lost, and frames or link setups that repeated
  without end. These rules are FluxNet's own unless a measurement is named.
- **Decision, as acceptance cases.** N0NODE has ports 0 and 1; N0PEER is a
  neighbour.

1. After a failed routing link N0NODE waits 1800 ticks before it calls, and
   answers N0PEER's SABM with UA at any time. A live 2002 node accepted the
   SABM of a restarted FluxNet neighbour; what it does in every other state is
   not known.
2. N0PEER sends a route list without a greeting (a node without `node_ssid`):
   keep the link, send nothing, say once in the log what to change.
3. One side of a joined or onward connection disconnects: deliver what has been
   acknowledged to it, then DISC the other side. Give up after 60 s without an
   acknowledgement. Nothing more is acknowledged to that side: it hears RNR
   while it is being served, and what it still has waiting is never taken. A caller's DISC during setup gets DM; a target that accepts
   afterwards gets DISC.
4. 24 I-frames waiting for one side: send RNR to the other. While busy, its
   I-frames are not delivered, queued or acknowledged (AX.25 6.4.10). At 8
   send REJ if any were discarded, else RR; on a DAMA slave port only in the
   answer to a poll. A station that sent RNR is polled until it is ready.
   This differs from FlexNet on purpose (maintainer's decision): FlexNet still
   stores and acknowledges some I-frames that arrive after its RNR; FluxNet
   takes none, and N(R) stays at the first frame not taken.
   The same applies to programs that stop reading, per link: a FlexNet
   application at 200 unread frames, ready again at 100 (FlexNet's numbers);
   a host-mode channel at 24 frames not fetched, ready again at 8. In all
   these cases the link counts the frames itself, so a busy computer does not
   take more. When ready again FlexNet sends an RR command with P. FluxNet
   does the same if nothing was discarded, else REJ, so that the frames come
   back at once.
5. A conversation listener with 64 frames waiting leaves the channel and is
   told.
6. A UI frame through the node: drop a copy from another port or station than
   the first that would go out on the same port within 60 s, a frame the station
   itself sent as one of the node's calls and that is handed back within 60 s,
   and more than 30 equal copies in 30 s. FlexNet is not known to suppress
   duplicates.
7. A discovered call that has not completed the greeting is forgotten 30 s (or
   three announcement intervals) after its last announcement or at its first
   ordinary text, and yields its slot to a new call when all 20 are taken.
   Neighbours that greeted keep the three chances of FD-24.
8. `idle_minutes`: data arriving for the user from an onward connection, or
   still queued on a link, counts as activity.
9. A channel process that is restarted gets its monitor subscribers and links
   back. Joined through connections are not moved to it.

10. A frame is lost and no REJ shows it (the REJ was lost, or nothing came
   behind the frame). A checkpoint recovers it. Ordinary link: an F response
   whose N(R) leaves frames out has them sent again at once (after RNR, when the
   peer is ready); T1 asks for such a response. DAMA station: a master's poll
   (RR or REJ command with P) that leaves frames unacknowledged is answered with
   RR F and the oldest one, then one per poll or new acknowledgement until none
   is left. A DAMA master sends one REJ and nothing more: its polls do the rest.
   This follows a FlexNet node as far as it is known (not measured). FluxNet
   differs: it sends that one REJ (a FlexNet master is understood to send
   none); a station sends only when polled, also after a REJ; an I-frame with P
   acknowledging part of what is out does not start repeating by itself.
11. T1 starts with the first outstanding I-frame. Only a frame that
   acknowledges outstanding I-frames restarts or stops it, or the answer to our
   enquiry (AX.25 v2.2), on DAMA links too. Data in either direction used to
   restart it, so a lost frame was not made good while other traffic went on.
   FlexNet restarts it with what it sends, and on DAMA links with every frame
   received (not measured); its T1 there is 90 s, and the poll recovers first.
12. Both ends call at once: each answers the other's SABM with UA and is
   connected when the UA to its own arrives (AX.25 v2.2, collision of equal
   commands). A SABM again before anything was heard from the peer is the same
   setup: UA, and what is queued is sent again from N(S)=0. A live 2002 node
   resets its counters on the late UA and greets again.
13. A live 2002 node sends its route changes only when asked for the turn with
   `3+`. N0NODE asks once after every greeting, after its own routes, also with
   nothing to send, and again 5 s after N0PEER has taken the turn without sending
   a route, unless such a request brought nothing within the last 3 minutes.
   Unanswered for 60 s, it asks once more; after 5 minutes it sets the link up
   again. A repeated `3+` from N0PEER is not an error (FD-31, case 6). The
   5 s, 60 s and 3 minutes are FluxNet's own.
14. A peer stops answering. A link is given up after N2 tries and no sooner
   than t1 and N2 describe with T1 doubling (45 s as they come), however short
   the measured round trip; a routing link with the default `[timing]` after
   80 s, and a call on one after 53 s, about the times of a FlexNet node. With
   T1 following a fast link alone, a link died after 1.5 s of silence. Tries
   beyond N2 are at most an eighth of that time apart. Host mode uses F x N.

- **Consequences:** the same unproto text sent over two ways through one node
  within a minute is passed on once per port it goes out on. A frame the node
  sent on a port without digipeating is not noted as its own. A loop whose first copy a node never saw
  from outside, with a round trip of more than a second and a source that is
  not a FluxNet node's own call, is not stopped. A spoofed announcement still
  keeps that call out of the shell for up to 30 s. Not verified on radio.

## FD-31 — One routing link for FlexNet and (X)Net neighbours

- **Context:** (X)Net speaks the same routing link with differences, and FluxNet
  dropped the link on several of them. The rules come from a description of
  (X)Net's behaviour. FluxNet has not been tried with a real (X)Net.
  On its own, (X)Net greets at once in both roles, repeats its greeting about
  every 189 s until it has ours (and sends neither probes nor routes until
  then), probes first within about 21 s and then about every 189 s, and looks
  for changes to send about every 21 s, asking for the turn if it lacks it.
- **Decision:** no setting for the neighbour's type. FluxNet accepts what either
  sends and sends what both understand. As acceptance cases, N0NODE with port
  SSIDs, N0XNT its neighbour:

1. N0XNT greets `30 3F 25 21 0D`: highest SSID 15, no capabilities. A greeting
   is `0`, `0x30` + highest SSID, any further bytes, CR; the fifth byte names
   capabilities unless it is that CR. A greeting without one is accepted also
   when our callsign would need a capability. We send our six bytes as before.
2. It greets again on a link that is up: forget its routes and what was offered
   to it and take the initial turn. Send our greeting again only if the last one
   is more than 60 s old (the 60 s are FluxNet's own). We never greet to ask
   for routes.
3. Route entries while we have the turn: learn them, keep the turn.
4. Entries while we are ending our turn: learn them, finish with `3-`. Another
   `3+` then: that one minus answers both.
5. `3+` while our own `3+` is unanswered (the requests crossed): send nothing,
   keep waiting.
6. `3+` while we do not have the turn and have not asked: answer `3-`. While an
   earlier minus of ours is not yet acknowledged, that one answers it.
7. A minus while we have the turn or are ending it: ignored; entries in the same
   message count.
8. A minus nobody asked for while we do not have the turn: pass it back, at most
   once in 60 s. The limit is FluxNet's own; two nodes that both pass such a
   minus back would otherwise answer each other for ever.
9. N0XNT reports a link time of 600 ticks or more, its greeting named no
   capabilities and our own mean is below 300: the value is left out of the cost
   and we probe again after 300 ticks. The value and the 30 s follow the
   description; the limit of 300 is FluxNet's choice. After five such probes in
   a row (FluxNet's choice) the usual delay applies, never less than 300 ticks.
   A link time that arrives before the greeting is ignored. We never send one unasked.
10. A cost limit without flag character is accepted; ours has one as before.
11. PID CF: ignored. PID F0 with exactly a link time or a probe: as PID CE.
    Other text with another PID ends the exchange as before. A PID CE message
    that is not understood, path queries included: ignored, logged once.
12. A route list with an entry that cannot be read: skip to the next space and
    go on; the other entries and the closing `+`, `-`, `:` or `;` count. Logged
    at most once in 60 s.
13. A link time above 4095 ticks counts as 4095; a route cost above 10000
    withdraws; a cost limit above 10000 counts as 10000.
14. The route list of a FluxNet node without `node_ssid` (whole entries, no CR)
    before the greeting: no answer, the link is kept (FD-30). A greeting that
    follows is taken. Anything else without a greeting ends the link after the
    usual 60 s.

- **Not done:** path queries (types 6 and 7). Answering them needs forwarding
  between neighbours, and what to answer when the query is for the node itself
  is not described. No compression.
- **Consequences:** a FlexNet node may drop a link on messages out of turn;
  FluxNet now takes them, and it answers a later `3+` with a minus where it used
  to ignore it. Exchanges in turn are unchanged. Tested between FluxNet nodes and
  against a scripted neighbour, not against a real (X)Net and not again against
  a FlexNet node.
