# flux_flexapi — FlexNet client-API compatibility shim

Run **unmodified 32-bit FlexNet applications on the FluxNet core.**

FlexNet apps (a terminal like `flextalk`, monitors, mailboxes) don't call the
kernel directly — they link `Flxapi32.dll`, which reaches the kernel through a
small set of named objects. On NT-family Windows there is **no kernel driver**:
the server side of that protocol is a user-mode process, `FLEXCTL.EXE`. This
sidecar **reimplements that server** — it creates the same named objects and
answers the same command RPC, but bridges each call to the FluxNet core. To an
unmodified app and its unmodified `Flxapi32.dll`, the shim *is* the kernel.

## The contract it implements

The FlexNet API gateway (NT-family transport):

- **`FlexNet API RAM`** — a **1224-byte** shared-memory request/reply mailbox
  (header dwords: `ready`, `req_pid`, `ack_pid`, `cmd`, `cmd_echo`, `status`;
  request bytes at +24, reply bytes at +624; success = `ack_pid==req_pid &&
  cmd_echo==cmd && status!=0`).
- **`FlexNet API Request`** / **`FlexNet API Reply`** — auto-reset signalling events.
- **`FlexNet API Mutex`** — serialises the single mailbox across client processes.
- **`FlexNet-Controller`** — the liveness mutex (hyphen — verified from the
  binaries); the shim **owns** it while running.

Object names are **bare** in the legacy profile and `Global\`-prefixed in the NT
profile. Which names a client must open depends on the profile *and* the session
the station runs in; see [Object names and sessions](#object-names-and-sessions-the-namespace-contract). `cmd`
doubles as the request opcode over a 47-entry command table; the connected-mode
terminal subset (`ax_init`, `l2_init_qso`, `l2_send_frame`/`l2_tx_frame`,
`l2_get_i`, `ch_state`, `l2_get_monitor`, …) is decoded per its verified
request/reply struct.

## Object names and sessions (the namespace contract)

The server half (this sidecar) and the client half (`sidecar/flxapi32`, and any
original `Flxapi32.dll`) must agree on **where** the named objects live.

**Windows rules this relies on** (Microsoft Learn, "Kernel object namespaces"):
- Services (session 0) use the **global** namespace by default. So a *bare* name
  created by a station running as a service is a global object.
- A process in a user session (Paxon in session 1) opens global objects only with
  the case-sensitive **`Global\`** prefix. A bare name means its own session.
- Creating a **file mapping** (and a symbolic link) in the global namespace *from a
  session other than 0* needs **SeCreateGlobalPrivilege**. Opening existing ones
  never does, and mutexes and events are not privilege-checked. A service, in
  session 0, needs no extra privilege. A normal user's desktop station *cannot*
  use the NT profile, because `CreateFileMappingA("Global\FlexNet API RAM")` is
  denied without that privilege (elevated admins have it).

**What the server creates** (`FLUX_FLEXAPI_PROFILE`, set from `station.toml`
`[flexapi] profile`; FluxStation's default is `legacy`, while the sidecar run
by hand without the variable defaults to NT):

| profile | prefix `P` | presence (owned mutex) | also creates (all `P` + name, null DACL) |
|---|---|---|---|
| `legacy` | none | `FlexNet-Controller` | `FlexNet API RAM`, `FlexNet API Request`, `FlexNet API Reply`, mailbox lock `FlexNet API Mutex`, `FlexNet Trace Data`, the six kernel events below, route section `flexnet_routes` + mutex `FlexNet AX.25 Routes`, IP region, … |
| `nt` | `Global\` | `Global\FlexNet Kernel` | the same with `Global\`, except: the mailbox lock is **`Global\FlexNet API Lock`** (2002 client; `Global\FlexNet API Mutex` is created as well, for clients of the earlier contract), the route section is **`Global\FlexNet AX25 routes`** (2002 client), and **`FlexNet Node Frame` stays bare** (as in the 2002 kernel) |

Paxon opens the kernel events and `FlexNet Trace Data` **without** `Global\` (and polls every
200 ms if that fails). So in the NT profile, when the server runs in the user's session (not
session 0), it also creates those events under their bare names, same type (manual-reset,
initially non-signalled), and pulses both copies together. A server in session 0 (the service)
cannot offer bare names to a user session; Paxon then polls, which is a documented limit.

`tests/named_objects.rs` (Windows) is the contract test: it starts the server and opens every
object of each profile from a client process (`names::contract`).

Both profiles also own a hidden top-level window of class **`FlexNet Control`**:
the 2002 client's `ax_init` looks for it with `FindWindowA` and otherwise
launches `flexctl.exe` and waits 30 s for it. `FindWindowA` sees only the
caller's desktop, so this helps a station in the user's session; a 2002 client
cannot find the window of a station running as a service (session 0).

The names are in `src/names.rs` (unit-tested), the single place to read them.
They are the names the original clients and kernels open and create.

**Kernel notification events** (manual-reset, null DACL, pulsed like the NT
kernel `flexnet.dll`). Paxon
2.0.0.1114 opens all six with `OpenEventA(SYNCHRONIZE, …)` and does not check the
handles:

| event | pulsed when |
|---|---|
| `FlexNet QSO Data` | RX I-frame data reaches a QSO (`RX` push) |
| `FlexNet QSO State Change` | a QSO's `l2_stat(0)` state changes (`LINK_STATE` push) |
| `FlexNet Channel State` | a channel's state changes (`CH_STATE` push) |
| `FlexNet Connect Request` | an incoming SABM is queued in a listen slot (`INCOMING` push; apps read it with `l2_get_sabm`) |
| `FlexNet Unproto Received` | a received UI frame is queued in a listen slot (`RX_FRAME` push; apps read it with `l2_get_ui`) |
| `FlexNet Node Frame` | never (node mode off). Bare name in both profiles |
| `FlexNet Trace Data` | after each monitored frame, `PulseEvent` on a manual-reset event (as the 2002 kernel). Paxon waits on it (bare name); flxtrace polls |

`FlexNet Digi`, also in Paxon's strings, is not a kernel object: it is the name
Paxon shows for its pseudo-port of channel 0x10.

`FlexNet API Mutex` is created by the server as well (since this commit). Clients
still `CreateMutexA` it, which then just opens the server's. So a client in
another session never has to *create* a global object.

**Where a client finds the server:**

| station runs as | profile | the objects are | a session-1 client must open |
|---|---|---|---|
| tray launcher / `start.bat` (user session N) | `legacy` | session N, bare | bare names (same session only) |
| Windows service (session 0) | `legacy` | global (bare names in session 0) | `Global\FlexNet-Controller`, `Global\FlexNet API RAM`, … |
| Windows service (session 0) | `nt` | global | `Global\FlexNet Kernel` (presence), `Global\FlexNet API RAM`, … |
| user session, elevated | `nt` | global | as above |

**The client rule** (for `flxapi32`, the client half; not implemented here):

1. **Global first.** If `OpenMutexA(SYNCHRONIZE, "Global\FlexNet-Controller")` *or*
   `OpenMutexA(SYNCHRONIZE, "Global\FlexNet Kernel")` succeeds, use prefix
   `P = "Global\"`.
2. **Else session-local.** If `OpenMutexA(SYNCHRONIZE, "FlexNet-Controller")`
   succeeds, use `P = ""`.
3. **Else** there is no server ("Kernel nicht geladen").
4. With `P`, open `P+"FlexNet API RAM"`, `P+"FlexNet API Request"` and
   `P+"FlexNet API Reply"`, and create-or-open the mailbox lock: `"FlexNet API
   Mutex"` with `P = ""`, `"Global\FlexNet API Lock"` with `P = "Global\"` (the
   2002 name; the NT server also still creates `Global\FlexNet API Mutex`). Use
   one prefix for all of them. Never mix a global presence with local mailbox
   objects.
4a. Route section: `"flexnet_routes"` with `P = ""`, `"Global\FlexNet AX25
   routes"` with `P = "Global\"` (mutex `P+"FlexNet AX.25 Routes"` in both).
4b. Events: `P` + name, except `"FlexNet Node Frame"`, always bare.
5. Re-run steps 1–3 on every (re)connect attempt instead of caching the first
   result. A station restart, or a switch between service and tray, can move the
   server between namespaces.

If both a service and a desktop station run, the client picks the service
(global first). Running both at once is not supported anyway: they share the
node name `fluxnet@127.0.0.1` and the web port.

The installer picks the profile: `nt` when the Windows-service component is
chosen, `legacy` otherwise (the "Support FlexNet apps" component). The
**original** 2000-build `Flxapi32.dll` opens bare names only, so it can reach a
station only in its own session (tray launcher, `legacy`). That cannot be fixed
on the server side. _Not yet verified on Windows:_ the table above beyond the
legacy-profile session-0 case observed in a test on Windows 11 (objects under
`Global\`/bare in session 0, none in `Session\1\`).

## Layout

| module | role | tested |
|---|---|---|
| `src/mailbox.rs` | the 1224-byte mailbox record codec | ✅ unit |
| `src/protocol.rs` | command numbers + struct shapes | ✅ unit |
| `src/dispatch.rs` | decode request → drive core → encode reply | ✅ unit |
| `src/core.rs` | `CoreClient` bridge trait + in-process `MockCore` | ✅ unit |
| `src/bridge.rs` | `BridgedCore` — local read mirror + push reader + action emitter | ✅ unit |
| `src/main.rs` (`cfg(windows)`) | the Win32 named-object server loop + Port wiring | compile-verified |

The gateway core is **pure and cross-platform** — it builds and unit-tests on any
host. The Win32 transport is behind `cfg(windows)`.

## Build / test

```sh
cargo test                                   # core, any platform
cargo run                                    # non-Windows: dispatcher dry-run
cargo check --target x86_64-pc-windows-gnu   # type-check the Windows server anywhere
```

On Windows the shim is **spawned by the FluxNet station as a supervised Erlang
Port** — it is not launched by hand; it talks to the core over stdin/stdout.

## The bridge to the FluxNet core

The shim runs as a **supervised Erlang Port** spawned by the station, talking to
the core over **stdin/stdout** (`packet: 4` framing). It's a **cache-and-push**
bridge, not per-call RPC:

- `BridgedCore` (`src/bridge.rs`) keeps a **local mirror** of readable state. Every
  client read/poll (`l2_get_i`, `ch_state`, `l2_get_monitor`, …) is answered from
  the mirror at memory speed — **no pipe traffic**. Only *actions* (connect, send,
  disconnect, monitor on/off, frames consumed) go out on stdout, and QSO numbers are sidecar-assigned
  so nothing blocks on a reply.
- The core **pushes** deltas (`RX`, `LINK_STATE`, `CH_STATE`, `MONITOR`) in on
  stdin; a reader thread folds them into the mirror.
- **Lifetime:** the shim lives exactly as long as the Port. When stdin reaches EOF
  (the station stopped, or the BEAM died), the reader thread ends the process
  (`run_reader_then` → `process::exit(0)`). The main thread is parked in the Win32
  serve loop and would never notice the pipe close on its own.
- The core side is `FluxChannel.FlexApi.Gateway` (in `flux_channel`), which decodes
  actions, drives a pluggable `Backend`, and sends its pushes back. A
  `LoopbackBackend` round-trips a real client through the whole shim without RF.

Why cache-and-push: the original API was shared memory, so apps may call it far
faster than radio speed (tight poll loops). Serving reads locally keeps that
memory-speed feel while the pipe carries only radio-bounded traffic. Wire format
(bodies; `packet: 4` frames them): action `[tag][payload]`, push `[tag][payload]` —
defined in `bridge.rs` and mirrored in the gateway's `Protocol`.

## Status & roadmap

Done: the mailbox codec, the terminal-subset dispatcher, the Windows named-object
server (cross-checked for Windows), the cache-and-push core bridge
(`BridgedCore` over Port/stdio ⇄ `FlexApi.Gateway`), **and the live `L2.Link`
backend** — `FlexApi.LinkBackend` drives real connected-mode AX.25 over a station
channel (connect → `L2.Link`; link events → `rx`/`link_state` pushes), tested on
the shared bus, and **auto-started + supervised at the station** from a `[flexapi]`
config section (`executable = "<path to flux_flexapi>"`).

Settled from the original's observable behaviour: the reply contract, that
request sizing is **per-command-implicit (no length field)**, and
the record layouts — `l2_get_i` = `{u16 len; u16 flags; info}` (now built),
`get_ident` = a NUL-terminated ident string, `l2_stat(0)` = link status `| 0x40`
when data is queued (now served). The liveness mutex name was corrected to
`FlexNet-Controller`.

The **96-byte FRAME descriptor** now uses the **real FlexNet layout**: callsigns
in the internal 7-byte form (6 ASCII, space-padded, `+ 0x30|ssid`, as the
original `build_call`/`strcall` exports produce it), the target at `+0x00`,
digis at `+0x28` (stride 7), count at `+0x0e`; `l2_tx_frame` honours the payload
length at `+0x1e`. So apps that read the peer callsign (e.g. flextalk's
`strcall(l2_get_f(qso))`) see the right bytes.

Not yet:
- **The exact src/dst field split** (`+0x00` vs `+0x07`) and the `+0x11`–`+0x27`
  mode/flag bytes — deferred to a focused look at what `flextalk` sends; the shim currently
  puts the target at the flextalk-verified `+0x00` and leaves the rest zero.
- The connecting/connected `l2_stat(0)` **state codes**, the monitor trace-frame
  header, and the `l2_get_i` `flags` word remain open questions.
- **Live validation** on real Windows against an unmodified FlexNet client, and a
  Windows-CI job that builds this crate.

## Sending data: the kernel's TX buffers

The shim sends connected-mode data the way both original kernels do (as measured
against the original FlexNet/32, 2000 kernel). Nothing goes on air per call:

- `l2_ialloc(qso, len)` allocates TX buffers: 256-byte buffers for QSOs of mode
  < 2 (`l2_fconnect`, incoming connects), one buffer of `len` bytes otherwise;
  refused (0) for more than 10 buffers, more than 300 bytes per buffer, or when
  the link is congested (14 I-frames outstanding, or a busy peer) or a disconnect
  is pending. The exact limits are _inferred_ from the 2002 kernel's behaviour
  (_TODO: verify_ by measurement).
- `l2_send_char` and `l2_puts` fill the first buffer. `l2_puts` expands `\t` to
  the next multiple of 8 columns and turns `\n` into `\r`. A full buffer is
  queued when the next character comes.
- `l2_bef(qso, 7)` queues the partly filled buffer, and `l2_send_frame` fills one
  buffer with its record. Each queued buffer is **one I-frame**, on air no larger
  than the port's `paclen`.

> **Silent without `l2_ialloc`.** `l2_send_char`, `l2_puts` and `l2_send_frame`
> drop their data when no buffer is allocated, exactly as the original kernels
> do. An app that writes without calling `l2_ialloc` first sends nothing, with no
> error. The known apps allocate first: Paxon (`l2_ialloc` + `l2_send_frame`),
> TNC32 (`l2_ialloc(handle, 300)` before sending), flxnod32 (`l2_ialloc`-gated
> output), flextalk (`l2_ialloc` + `l2_send_char`, _inferred_).

`l2_get_i` returns the oldest received I-frame until `l2_bef(qso, 0x0f)` (or
`0x11`) consumes it. Each consumed frame is reported to the core (`RX_DONE`
`{u16 qso}`); the core sends RNR on a link with 200 unread frames and is ready
again at 100.

## When a client goes away (QSO lifetime)

Like both original kernels, the shim cannot see a client process end, and
neither `ax_exit` nor `appl_watchdog` closes a QSO (measured against the
original FlexNet/32, 2000 kernel). A QSO
lives on at L2 — the core's link keeps answering the peer, T1/T3 run — until:

- **its poll timer runs out: 180 s** (`POLL_TIMEOUT`) after the last
  `l2_stat(0, q)` for it. Only `l2_stat(0, q)`, QSO creation and the release
  reload it; other `l2_stat` selectors don't. A client restarted in time finds
  the QSO again (`l2_get_qnum` matches in any state) and keeps it alive by
  polling it;
- **`l2_bef(0x12, q)`** sets that timer to **3200 s** (`BEF12_TIMEOUT`, 32000
  ticks; Paxon calls it on a graceful exit). Measured against the original
  FlexNet/32: released 3200.7 s after `l2_bef(0x12)`, the peer's polls answered
  until then;
- **or it sat idle for 1800.1 s** (`IDLE_RELEASE`, `0x4651` ticks) while neither
  connecting nor connected.

Then the shim releases the QSO **locally, sending no frame** (no DISC, no DM):
DISCONNECT kind 3 to the core, which stops the link; the QSO number is free.
The serve loop runs these timers at least once a second, with or without
requests.

## Opcode coverage

Against the commands the original 2002 kernel (`flexnet.dll`) answers.
Paxon 2.0.0.1114 uses `01 03 05 08 0b 0c 0f 11 12 13 14 15 16 17 18 19 1a 1e
25 27 36` (observed); all of these have handlers.

| status | opcodes |
|---|---|
| served | `01 03 05 07 08 09 0a 0b 0c 0d 0f 10 11 12 14 15 16 17 18 19 1a 1b 1c 1d 1e 1f 20 21 22 23 24 25 26 27 2b 2f 35 36 38 39 3c` (`08 09 0a 17` + `l2_bef` 7: see the TX buffer note) |
| served, partly | `21` calibrate (no-op); `26` get_stat (dword 3 frames received, dword 4 frames sent while a monitor runs, the rest 0; provisional); `29` l1_init (reports the OR of `ch_active`, re-initialises nothing); `2b` l1_version (FluxNet's version); `1a` l2_stat funcs 3/4/7/8 (a fresh link's values: 0, 40, 1280, 12), 5 (ticks since the link last reported TX activity), 10 (1 while DCD holds a half-duplex channel), channel 0x22–0x26 (read 0); the values not yet settled are in `bridge::provisional`; `l2_bef` funcs 8–0x15 except 0x0f/0x11 (no-op) |
| status 0 on purpose | `02` version (both kernels answer 0 on NT); `27` check_node (node mode off); `2e` nodpl (node mode off: no node frames) |
| no case in the kernel: status untouched | `04` l2_check_path, `06`, `0e` appl_watchdog, `13` l2_ack_monitor, `28` drvsegs, `2d` nogpa, `30` get_int_count, `31`–`34`, `3f`, and anything above `0x40`; also `37` l1_sp and `40` set_nc, whose cases write no status (node mode is off, so `set_nc` stores nothing) |
| channel-driver queries (FLEXCTL 2002), answered for "no FlexNet driver behind the port" | `2a` l1_zch = 0, `3a` cdrv = 0, `3b` cfg_info = empty string (channel 15: the `get_mc` call), `3d` chhcfg = 0 (15: 2), `3e` dok = port served |
| case in the kernel, not served yet (status 0) | `2c` l1_scale (the driver's timing scale; unit not known) |

**Reply status, as the kernels do it** (`dispatch.rs` `Reply`; measured against
the original FlexNet/32). Scalar results go in `status` itself (and the
reply's first dword), so a 0 result is status 0. Record results are status 1
with the record, or status 0 for "none". Void handlers and opcodes without a
case never write `status` or the reply area: the client sees the previous
command's status and reply bytes, exactly as with the original kernels. No
client is known to check the status of those calls.

## Drop-in on Windows: running the real FLEXCTL

The Windows goal is **drop-in** — the operator keeps FlexNet's own control panel
(`FLEXCTL.EXE` + its plugins), which run as **clients** against this shim, so the
user changes nothing. FLEXCTL's `flexnet.dll krnl()` self-hosts a kernel unless one
is already present; the presence test is a **single object** — a mutex
**`Global\FlexNet Kernel`** (`CreateMutexA` answering `ERROR_ALREADY_EXISTS` means "a kernel is
already running"; no version handshake).

**Implemented:** on the **NT profile** (default) the server owns
`Global\FlexNet Kernel` with a **null DACL** (so a SYSTEM service and the user's GUI
both see it) and serves the `Global\`-prefixed mailbox — so `krnl()` returns
"already running" and FLEXCTL runs as a client. `FLUX_FLEXAPI_PROFILE=legacy`
selects the bare 2000-build names + `FlexNet-Controller` instead. **No stub
`flexnet.dll` is needed** — owning the mutex suffices (a stub would also have to
beat FLEXCTL's `chkf` CRC self-check on the DLL).

**Trace stream (flxtrace, Paxon) — served.** The server serves
`l2_set_monitor`/`l2_chk_monitor`/`l2_get_monitor` and pulses the manual-reset
`FlexNet Trace Data` event after each monitored frame (Paxon waits on it;
flxtrace polls from its timer and opens no event).
Like the kernel, the shim keeps one **monitor slot per client** (keyed by
`req_pid`) with that client's 13-byte `l2_set_monitor` filter (port mask, flags,
direction mask, callsign); `l2_chk_monitor` answers "slot still exists". A record
is the frame's 96-byte FRAME header (dest/src, repeated digis, type, C/PF, N(R)/N(S),
direction at `+0x19`, `+0x24` = 0 as in the original, …) plus the payload (`bridge::trace_record`). The core side taps the station
channel (`LinkBackend`: `monitor_set` → subscribe → each frame becomes a `MONITOR`
push).

**axroute (AX.25 routes) — served.** The server creates the route section
(2.4 MB; `flexnet_routes` in legacy, `Global\FlexNet AX25 routes` in NT) and the
`FlexNet AX.25 Routes` mutex. (In the original the client DLLs create both; the
server creating them first lets clients in another session just open them.) On
a `ROUTES` push the reader **writes the region** (`routes.rs`: 12-byte header +
stride-49 records sorted by dest call, internal 7-byte callsigns) under the
mutex, so `axr_*` / axroute see a live table. It also sets an event named
`FlexNet Route Change`; in the original that name is a registered window
message that `axr_chk` broadcasts, so nothing waits on the event. The core side taps the **L3 router** (`LinkBackend` +
`Gateway`: a 5 s `:refresh_routes` tick maps `Router.routes/1` → a `ROUTES` push).

**iprmgr (IP routes) — region served (empty).** The server creates the
`Global\FlexNet IP Routes` mapping + its `Update Mutex` and writes the header with
the **version token `[5] = 8`** — iprmgr's `ipr(1)` probe *unloads* the plugin if
the region is absent or the version isn't 8, so a bare mapping won't do. FluxNet
has no IP-over-AX.25 routes yet, so the table is empty (`count 0`); the 98-byte
record layout (`ip_routes.rs`) is ready for when that feature lands.

**NT parameter window — surface served.** The server creates the
`Global\FlexNet Parmwindow` event the built-in window's thread `OpenEventA`s, and
the mailbox serves the channel-param commands (`get/set_chmode`, `get/set_txdelay`,
`get_chbaud`, `calibrate`) from a per-channel param mirror. (The param window is
NT-native — flxparms itself is pre-NT/dropped.) The exact reply *widths* for those
commands aren't in the RE'd struct doc, so they're best-effort (chmode/txdelay u8,
chbaud u16) — a documented gap to confirm on Windows.

Pending: **on-Windows validation** — does a real FLEXCTL come up as a client with
flxtrace / axroute / iprmgr / the param window all live — plus confirming the
param command widths and the pointer-return record internals against a real client.

## Clean-room

This shim re-expresses the FlexNet API **interoperability contract** — the named
objects, the mailbox record, the command/struct layouts — as protocol facts, in
original Rust. It contains no FlexNet source, binaries, or code listings. See the
FluxNet clean-room note (`docs/architecture.md`) and FD-6.
