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
| `src/main.rs` (`cfg(windows)`) | the Win32 named-object server loop | compile-verified |

The gateway core is **pure and cross-platform** — it builds and unit-tests on any
host. The Win32 transport is behind `cfg(windows)`.

## Build / test

```sh
cargo test                                   # core, any platform
cargo run                                    # non-Windows: dispatcher dry-run
cargo check --target x86_64-pc-windows-gnu   # type-check the Windows server anywhere
# on Windows:
cargo run --release                          # start the shim server
```

## Status & roadmap

Done: the mailbox codec, the command dispatcher for the terminal subset, and the
Windows named-object server — all compiling (the server cross-checked for
Windows) with the core unit-tested.

Not yet:
- **Real FluxNet-core client.** `main.rs` wires the dispatcher to `MockCore`; the
  next step is a client that reaches the FluxNet Elixir core over a local socket
  (connect/disconnect via `L2.Link`, send/receive frames via the channel, monitor
  via the trace stream).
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
