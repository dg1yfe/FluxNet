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
- **`FlexNet Controller`** — the liveness mutex; the shim **owns** it while running.

Object names are **bare** (no `Global\` prefix) to match the client. `cmd`
doubles as the request opcode over a 47-entry command table; the connected-mode
terminal subset (`ax_init`, `l2_init_qso`, `l2_send_frame`/`l2_tx_frame`,
`l2_get_i`, `ch_state`, `l2_get_monitor`, …) is decoded per its verified
request/reply struct.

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
  disconnect, monitor on/off) go out on stdout, and QSO numbers are sidecar-assigned
  so nothing blocks on a reply.
- The core **pushes** deltas (`RX`, `LINK_STATE`, `CH_STATE`, `MONITOR`) in on
  stdin; a reader thread folds them into the mirror.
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

Not yet:
- **Server-side request sizing (`inlen`)** and the **pointer-return record
  internals** (`l2_get_i` 320 B, `get_ident` 20 B, monitor 406 B, the 96-B FRAME
  descriptor) — a documented reverse-engineering gap; cross-checking
  `FLEXCTL.EXE`'s reply construction is the next RE step.
- **Live validation** on real Windows against an unmodified FlexNet client, and a
  Windows-CI job that builds this crate.

## Clean-room

This shim re-expresses the FlexNet API **interoperability contract** — the named
objects, the mailbox record, the command/struct layouts — as protocol facts, in
original Rust. It contains no FlexNet source, binaries, or disassembly. See the
FluxNet clean-room note (`docs/architecture.md`) and FD-6.
