# FluxNet ⇄ FlexNet compatibility

FluxNet is an independent, **clean-room reimplementation of FlexNet** — the classic packet-radio
stack, router and node software (PC/FlexNet on DOS, FlexNet/32 on Windows) by Gunter Jost (DK7WJ) and
the FlexNet team. Its design goal is to be a **compatible replacement**: to drop into the same
networks and talk to FlexNet nodes, FlexNet-compatible TNCs and internet-linked FlexNet stations,
using the same on-air / on-wire contracts.

This document tracks, honestly, **what is compatible today and at what level**. It is the companion to
the [clean-room note](architecture.md) and decision [FD-6](decisions.md).

## What "compatible" means here (and what it does not)

Compatibility is achieved by **independently implementing the same public protocol contracts** — the
open [AX.25 specification], the published [KISS] protocol and its RMNC/SMACK CRC extensions, the
public [6PACK specification], and the well-known AXUDP/AXIP encapsulation conventions — and proving
them with **golden test vectors** (input→output facts; see [FD-7](decisions.md)).

It is **not** achieved by translating, linking, or deriving from FlexNet's code. FluxNet shares no
source with FlexNet and contains no proprietary binaries or material derived from their code. Per
[FD-6](decisions.md), interop details are re-expressed from the **public interoperability
contract** — the bytes two programs must exchange to talk — and observed behaviour, never lifted
from a prior implementation. Studies of FlexNet's behaviour are kept outside this repository and
are not cited here.

## Target: FlexNet's complete feature set

FluxNet aims at **FlexNet/32's complete feature set**, not a subset. Every FlexNet feature that is
identified will be implemented and then verified against the original. Features not built yet are
listed below as ⏳ **Planned**. The decision is [FD-13](decisions.md).

## Compatibility levels

| | Level | Meaning |
|---|---|---|
| ✅ | **Wire-compatible — verified** | Implemented to the same on-wire contract **and** cross-checked against a live counterpart (e.g. Direwolf/soundmodem) or exhaustive golden vectors. |
| ◑ | **Wire-compatible — by contract** | Implemented to the same on-wire contract and vector-tested, but **not yet cross-tested against a live FlexNet counterpart** on the air. |
| ◐ | **Functional** | Same capability and interoperates at the AX.25 layer, but FluxNet uses **its own format/grammar** at a higher layer (not byte-identical). |
| ⏳ | **Planned** | On the roadmap; not implemented yet. |
| ✕ | **Out of scope** | Intentionally not reimplemented. |

## Matrix

| FlexNet component / feature | FluxNet equivalent | Level | Notes |
|---|---|---|---|
| **AX.25 L2** — connected mode | `flux_core` L2 link (`gen_statem`) | ◐ | Modulo-8 connected mode checked with Direwolf over audio loopback. Repeating other controls does not add extended-mode support to the local link. |
| **KISS** host↔TNC framing | `KISS.TCP` / `KISS.Serial` | ✅ | Public [KISS] protocol; connected mode checked with Direwolf 1.8.1 over TCP. Serial KISS, hardware TNCs and other soundmodems remain unverified. |
| KISS **RMNC** link-CRC (`kiss.dll` RMNC mode) | `crc: :rmnc` | ◑ | Published RMNC KISS-CRC (DK7WJ lineage, shared with TheNetNode "RKISS"); golden-vector gated. |
| KISS **SMACK** link-CRC | `crc: :smack` | ◑ | Published SMACK extension (CRC-16/ARC, cmd-MSB flag; DL5UE/DK5SG); golden-vector gated. |
| **6PACK** host↔TNC (`6pack.dll`/`6pack.exe` + TNC2 EPROM firmware) | `SixPack` codec + `SixPack.Serial` | ◑ | Public [6PACK specification] (DG2FEF); FluxNet implements the **PC/host** side; codec vector-tested; sends the ring auto-config byte `0xE8` every second so a TNC gets its address, counts and reports undecodable frames _(the address assignment is not yet confirmed on a real TNC)_. Host channel access from the TNC's DCD / RX-announced priority bytes, as FlexNet's kernel does (below). |
| **AATiS AS296** USB modem (`as296.dll`, USB HID, RMNC CRC-KISS in 8-byte reports) | `flux_as296` sidecar (hidapi) + `FluxChannel.AS296` | ◐ | Compatible with `as296.dll`'s observable behaviour: same feature-report config, chunking, status demux and KISS TXDELAY. Importer maps `Mode`/`TxD*` 1:1. Loopback fake tests and one field report of receive, transmit and digipeating using an AS296 at 9600 bit/s. AS607 accepted (PID `0x0607`), untested. |
| **Kernel channel access** (L1: DCD-gated deferral, random backoff, post-burst base wait; the 2002 kernel) | `ChannelAccess` + `TxQueue` on KISS serial, 6PACK, AS296 | ◐ | Mirrors the 2002 kernel's model (gate, per-port queue, half/duplex backoff, base/busy wait, heard list). The port-mode letters, the DAMA master and slave are rows below (user manual §5.6.1). |
| **Port mode `x` — TX off**, **`-` — port off** | `FluxChannel.PortMode`, every transport (`port_mode`) | ◐ | `x`: frames are reported sent but nothing goes on air; receive, L2 and API keep working; clearing it restores TX at once. `-`: TX refused, received frames dropped. Not yet compared with the original on air. |
| **Port mode `u` — refuse a DAMA master** | `FluxChannel.PortMode` + `L2.Link.refuse/2` | ◐ | A DAMA-marked command with P on a connected link: one I-frame `DAMA master not allowed` (PID F0, no line end, only without digipeaters still to pass), then DISC once everything is acknowledged; the application sees only the disconnect. |
| **DAMA slave** — a link polled by a DAMA master | `FluxChannel.Dama` (the port gate) + `L2.Link` (`deliver/3`) | ✅ | Measured on both FlexNet/32 builds and replayed (`test/vectors/dama-vectors.json`, test `FluxChannel.DamaVectorsTest`, [FD-20](decisions.md)): silent until polled; an opening that ends 100 ms after its first frame; the adaptive window; SABM without P in a poll opening; the ≈ 2 s exit; an unmarked poll opens nothing; a disconnect drops the link without DISC and later polls get DM F (provisional: the cause is not established). Deviations: one opening carries all the I-frames the window allows where the original (in an emulator) got 0-1 out; the second held link's DISC (the original once sent DISC without P, FluxNet drops it like the first). After leaving slave mode FluxNet's normal L2 recovery polls with RR P where the original repeats the I-frame with P (not DAMA). |
| **Port mode `m` — DAMA master** | `FluxChannel.Dama` (marking, poll scheduler, TX block) + `L2.Link` (`deliver/3`) | ✅ | Measured on both builds and replayed: every originated frame marked; the original's poll pacing from its rules, tick-exact and with no fitted value (selection countdown by credit, a pass starting after the last polled link, an empty pass at the end of the list, 6-tick passes, the pass timer zeroed by an F, a new link polled at once), two links to one neighbour, bursts up to the adaptive window (2, +1 to 7) with P on the last, an immediate burst after the station's I-frame, beacons after the next poll, answers to station polls at once, a silent station dropped ≈ 90 s after its first unanswered poll without DISC/DM, `m` set at run time. 22 of 27 vectors replay, 5 are listed deviations (the S1 and S2 slave cases of both builds, the unexplained stall of D3b). Provisional: digipeated frames are not marked. `*** too many polls` (with `u`) stays code-only: the original could not be made to send it either. Constants in `FluxCore.Dama`. |
| **Port mode `s` — shared transmitter** | `FluxChannel.Turns` + `ChannelAccess` (KISS serial, 6PACK, AS296) | ◐ | The original's turn machine on a 100 ms tick: a 1 s turn from the grant tick, the next `s` port after the last holder when none is busy (a scan that reaches the end of the list grants nothing that tick), 10 s hold-offs swept one port per tick. One `s` port cycles at 1.1 s, 0.9 s free and 0.2 s blocked, as measured on the original. |
| **AXUDP** — FlexNet's `axip.dll` (AX.25 + CRC-16/X.25 FCS over **UDP/93**, peer auth by source IP:port) | `AXUDP` (`gen_udp`) | ✅ | Matches the documented `axip.dll` contract byte-for-byte (UDP payload = AX.25 + X.25 FCS; default port 93; source-IP+port auth). Peer names are looked up again while running (`peer_refresh`, FluxNet's own). Measured against a live 2002 FlexNet node over loopback UDP, including three-port forwarding and joined links. |
| **AXIP** — raw IP **proto 93** (the DOS `ippd` lineage) | `AXIP` (raw `:socket` via the `flux_rawfd` helper) | ◐ | Implements the proto-93 encapsulation contract. **Note:** FlexNet/32 on **Windows** carries AX.25 over **UDP** (`axip.dll`), not raw proto-93 — use **AXUDP** to reach FlexNet/32 stations; raw AXIP is for proto-93 peers (Unix/DOS-style). |
| **Inter-node routing and FIND** | `L3.Protocol.FlexNet`, `FluxNode.Search` | ◐ | With port SSIDs, neighbours negotiate uncompressed PID CE links, measure costs and exchange updates in turns. Mode `a` enables discovery. FIND can poll explicit search paths and report returning DMs to a logged-in user. Without port SSIDs only local matches are reported. Remote results are uncorrelated hints. A live 2002 node's polled UI response and returning DM result matched, including the user prompt. A live 2002 node also negotiated an uncompressed routing link and accepted an SSID-range advertisement. When FluxNet switched to an alternate upstream peer on withdrawal, the original accepted the new metric. It used its addressed-SSID fallback after the final withdrawal. Joined connections traversed both nodes. Compression, other peers and field timing remain open. |
| **Multiple ports and a node that routes between them** | `[[port]]` config, per-port channels and listeners | ◐ | Tested over local AXUDP links. A logged-in user's CONNECT command and a frame naming the node as a digipeater follow different rules. |
| **Onward connect from the node** | `FluxNode.Session` + `FluxChannel.Claims` | ◐ | Keeps the user's callsign. With port SSIDs the path can retain earlier digipeaters and route through neighbours. Measured on a live 2002 node over AXUDP: refusal, acceptance and target DISC streams match except the identification banner. Slow setup displays progress after about two seconds. Retry timing and final failure remain open. |
| **Digipeating across ports** | `DigipeaterNode`, `NodePath`, `Through` | ◐ | Enable both ports. With `node_ssid` the node selects one output, rewrites its return SSID and joins separate links for SABM. Without it, direct reach can select another port, otherwise repeat on ingress. A 13-input live 2002 AXUDP measurement matched all 12 output frames and ports byte for byte (`test/vectors/node-through-vectors.json`). Relative output order across ports differed in one case. Real radio tests and remaining forwarding cases are pending. See FD-22 and FD-23. |
| **Static routes** | `[[route]]` (`FluxCore.StaticRoute`) | ◐ | FluxNet's own format: destination, port, optional digipeaters; local, not advertised. |
| **Node user command shell** / prompts | `flux_node` command layer | ◐ | The port-SSID profile matches measured CONNECT acceptance/refusal, reconnection, FIND replies and the tested conversation streams. Identification text is FluxNet's own. Other administrative commands and shell output remain incomplete. |
| **Conversation channels** | `FluxNode.Convers`, `Session` | ◐ | With port SSIDs, bare CONNECT lists users and selects a shared channel. A live three-port 2002 AXUDP run matched all 27 non-banner outputs, including public text, private delivery to a user choosing a channel, private delivery across channels and exit. Other slash commands, link-loss notices and optional idle disconnect tested locally. Congestion handling, privileged exemptions and precise timing remain open. |
| **IP-over-AX.25** — `ipax.dll` + `IPAX.VXD` / `ipover.sys` (TCP/IP carried over radio) | `FluxCore.IP` + `FluxChannel.IP.Gateway` + the `flux_tun` sidecar | ◐ | Host side: Linux TUN, macOS utun (setuid helper), Windows Wintun (service), MTU 576 (the original: 1500; [FD-14](decisions.md)). Datagram mode: PID `0xCC`, RFC 791 fragmentation to 256 B as the original. Connected mode: TCP over AX.25 links (all protocols with `vc_all`), as the original selects it; PID `0x08` segmentation and reassembly in the original's even split; VJ (RFC 1144) decompression always; compression opt-in with the original's gate (the route's `vj`, or, with `vj_auto`, once VJ from that peer decoded — the original does the latter always), and the original's compressor: slots kept on every link datagram, 300 s slot expiry, its shape check (flags word not compared), its C-bit rule, no IP-ID delta for the host's own datagrams. AX.25 ARP answering, tolerating the original's reply quirks. Learning inside a configurable learn table. IP links as the original manages them: one per station, at most 100 (DM beyond), a per-destination queue aged at 59 s with retransmitted TCP segments moved to the back (the original's match fields), one service pass on every event and at least every 50 ms, reconnect on the next pass while datagrams wait, idle close after 180 s discarding unsent data, close (discarding) on the 4th consecutive unknown-PID I-frame; UI accepted to the IP call or `QST`. FluxNet additions, off by default: a connect hold-off and a queue cap. Deliberate deviations ([FD-14](decisions.md)): reconnects paced to one per T1, no TCP retransmission drop, RFC 791 DF and option handling; `flexnet_identical = true` restores the original's behaviour for these. One deviation it keeps: ICMP errors to the host carry the offending datagram's destination as source, where the original's own address would be discarded by the host. `vc_mode = "all_but_udp"` gives the older original's choice of what goes connected. Forwarding radio to radio as the original decides it (TTL, ICMP 11/0 and 3/4, no reassembly, VJ per link), with FluxNet's deviations in [FD-15](decisions.md): a configurable destination scope, the permanent-sender hand-off as its own option, a loop guard, rate-limited ICMP, ICMP 3/1 after 59 s without a route. Checked against the original's IP gateway measured in a two-station lab (`test/vectors/ip-vectors.json`, test `FluxChannel.IP.VectorsTest`, run with `flexnet_identical`): 65 of 75 vectors replay exactly, including the six where a default route appears while datagrams wait for one; 3 are deliberate deviations (an accidental ICMP burst cap, the L2 retry schedule to a silent station, the connected-mode idle polling); 7 are not replayed (5 connected-mode L2 exchanges compared frame by frame, 2 measurements marked invalid). Routes can be changed while the station runs (console, API) and the changes are kept over `station.toml`'s ([FD-19](decisions.md)). The `IPR.FPR` import comes next. Distinct from AXUDP/AXIP (opposite direction). |
| **Legacy 32-bit Windows client API** (shared-memory RPC used by FlexNet client apps) | `flux_flexapi` sidecar | ⏳ | [FD-5](decisions.md): an isolated Windows sidecar to run **unmodified** legacy clients against the FluxNet core. **Multi-port like the original** — routes each connect/UI to the channel the app selects in the FRAME descriptor's port byte (+0x10). Checked against the 2002 kernel's measured answers: all 194 measured calls of that session replay in order and match (`flux_flexapi` test `the_2002_session_replays`), except these deliberate deviations: `cdrv` for channel 15 crashes the original, FluxNet answers it like an unbound channel (and keeps serving, where the original then answers nothing); `cfg_info` returns an empty string for every channel (the original's AXIP driver gives its peer address); `build_frame` zero-fills the whole 96-byte descriptor (the original writes only the fields it sets); zero-filled TX monitor bytes. Version and ident texts are FluxNet's by default; `[flexapi] identical_strings = true` gives the original's (user manual §6.4). Awaits on-Windows validation of the named objects (`tests/named_objects.rs`). |
| **Channel/port config migration** — FlexNet's live config in `HKLM\Software\FlexNet\Drv32\Channel N` (per-channel driver DLL + params, edited by FLEXCTL) | `mix flux.import_flexnet` → `station.toml` (`FluxCore.FlexNetImport`) | ◐ | One-shot migration **on the FlexNet PC**: reads each channel from the registry (on 64-bit Windows the 32-bit view `HKLM\SOFTWARE\WOW6432Node\FlexNet\Drv32` first, where 32-bit FLEXCTL's writes are redirected _(inferred from WOW64 redirection, not tested with a real FLEXCTL)_, else the native path; the path used is reported and written into the TOML header) and maps it to a `[[port]]` (6PACK/KISS/AXUDP map directly; soundcard/IPX/node are emitted as review comments — nothing silently dropped). Also offered as an **"Import my FlexNet config"** checkbox in the Windows installer (pre-selected when FlexNet is detected). The output is a reviewed starting point, never a silent takeover; an existing `station.toml` is never overwritten. |
| **Route / IP-table persistence** — FlexNet `.FPR` route tables, `iprmgr` IP map | TOML config + JSON store | ⏳ | FluxNet uses its own formats natively; import/export of FlexNet **route/IP** tables for migration is a stated goal ([FD-3](decisions.md)). For the import: the IP route file keeps only the peer callsign; the digipeater path and the per-peer VJ flag come from the AX.25 route file, so both are read. A bad header CRC resets the header but the records still load; a record with a bad CRC is skipped. Entry kinds: learned, manual and permanent entries never age (only placeholder entries are evicted, oldest first); learning overwrites manual entries, never permanent ones. FluxNet's configured routes are "permanent". |
| **WA8DED host mode** (`JHOST1`) — the TNC side that terminal programs such as TNT expect from a TNC running TheFirmware | `flux_hostmode`: `[[hostmode]]` over TCP or a pty (`flux_pty` sidecar, macOS/Linux) | ✅ | Not a FlexNet/32 component; built to a behaviour spec of TheFirmware 2.7b's host mode (no TF, TFKISS or TNT code). Host channels 1..n are L2 links on one port, channel 0 unproto, monitor and status. Each connection starts in terminal mode; `QRES` resets the session, never the station ([FD-18](decisions.md)). Compared with TF 2.7b and run with TNT 1.9.2 (TCP and pty): byte-identical, including all 12 monitor header types with digipeaters (the ` [DAMA]` tag for DAMA-marked frames came with DAMA support, FD-20), the `LINK RESET fm` status and the terminal-mode echo of TNT's entry string. Differences that are not deviations: the `K` clock belongs to each session (it starts at `00/00/00 00:00:00` and is set by the program), and `@B` answers a fixed `1000` free buffers. |
| **IPX transport** — `ipx.dll` | — | ✕ | Obsolete Novell IPX link; out of scope. |

## Deliberate differences (non-goals)

FluxNet reimplements FlexNet's **externally observable behaviour**, not its internals. It does **not**
reproduce FlexNet's Windows VxD/NDIS drivers, its Win9x/DOS specifics, its process/module layout, or
its internal APIs. The engine is a modern Erlang/OTP + Rust design (see [architecture.md](architecture.md)),
and where a modern idiom serves users better than a 1990s constraint, FluxNet takes it — as long as
the **on-air / on-wire contract** is preserved.

Take **ports** as an example of matching the capability without copying the internals. FlexNet's L2
core caps at **15 loadable transports** (`0x00`–`0x0E`), plus a `LOOP`/`SHELL` local-session plane at
`0x0F` (the **node's** endpoint when `flxnod32` is loaded) and an `APPL` application-client plane at
`0x10` — 17 addressable ports in one kernel (verified in `flexnet.dll`). FluxNet matches the
capability: **one station runs many ports** (a `[[port]]` per frequency in `station.toml`), each an
independent L2 channel with an optional digipeater. The node's `CONNECT` command selects a port
using a static route, a learned route or a directly heard station. With assigned node port SSIDs, it can also use a configured neighbour or the addressed SSID. FluxNet drops the
internal ceiling: there is **no fixed 15-port limit** (N is bounded only by host resources), and you
can still scale out with more stations on top.

## Verification status — read this before trusting a ✅/◑

The levels above are deliberately conservative. A **◑ ("by contract")** means FluxNet implements the
same bytes and passes its own vectors, but the pairing has **not yet been run against a live FlexNet
instance**. Promoting a row from ◑ to ✅ requires an actual on-air / on-wire interop test against
FlexNet (or a FlexNet-compatible counterpart). Those tests are tracked as roadmap items; this table
will be updated with the evidence when they pass — not before.

---

*References are to **public** specifications and conventions only:*

[AX.25 specification]: https://www.tapr.org/pub_ax25.html "AX.25 Link Access Protocol v2.2"
[KISS]: http://www.ka9q.net/papers/kiss.html "The KISS TNC protocol (Chepponis/Karn)"
[6PACK specification]: https://www.linux-ax25.org/wiki/6pack "6PACK — DG2FEF (transl. HB9JNX)"
