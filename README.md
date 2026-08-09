# FluxNet

**A modern, cross-platform AX.25 packet-radio stack — bridging packet radio's past to the present.**

FluxNet is a clean, from-scratch implementation of the classic AX.25 packet-radio protocol stack,
router and node — the kind of software that ran amateur-radio networks for decades — rebuilt for
64-bit Windows, Linux and macOS on a runtime designed for exactly this job.

The name is a nod to the **flux capacitor**: it's what makes packet radio time-travel possible,
carrying a 1990s protocol into the present without losing interoperability with the stations,
networks and even the original client applications that are still on the air.

> **Status: KISS-first vertical slice — connected-mode QSO working end-to-end.** The `mix` umbrella
> runs the full spine:
> - **`flux_native`** (Rust NIFs): CRC-16/X-25, callsign codec, KISS framing + SMACK checksum —
>   golden-vector gated.
> - **`flux_core`**: AX.25 address/frame codec + the **L2 link as a `gen_statem`** — a fairly complete
>   AX.25 v2.x connected mode: SABM/UA/DISC/DM, I-frames with V(S)/V(R)/V(A) and a k-window, **REJ**
>   recovery (both directions), **RNR** flow control, a **timer-recovery** state with polled RR(P=1)
>   enquiry up to N2, the **T3** idle keepalive, N(R) validation, and P/F handling.
> - **`flux_channel`**: KISS codec + real transports — **KISS-over-TCP** (`gen_tcp`; Direwolf,
>   soundmodem, UZ7HO, or another node) and **KISS-over-serial** (`circuits_uart`; hardware TNCs) —
>   plus an in-memory loopback for tests.
>
> Two nodes complete a real connected-mode QSO over **actual TCP sockets** (and via the loopback);
> the recovery paths are covered by direct FSM tests plus property tests (`mix test`: **192 passing**,
> 0 warnings). Next: L3 routing / digipeater. See [`docs/architecture.md`](docs/architecture.md).
>
> **Build:** requires Elixir/OTP and a Rust toolchain. `mix deps.get && mix test`.

## What it is

- An **AX.25 Layer-2 engine** (connected-mode links with the full state machine, timers and
  retransmission), a **Layer-3 router/digipeater**, and **IP-over-AX.25** — all in user space, no
  kernel driver, no dependency on any OS-provided AX.25 stack.
- **Channels** for talking to the radio: **KISS** (over serial and TCP — Direwolf, soundmodems,
  hardware TNCs) and **AXUDP / AXIP** (internet-linked nodes) first; more later.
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

## Repository layout (target)

```
fluxnet/
  README.md            this file
  docs/                architecture, decisions (ADRs), protocol notes
  apps/                Elixir umbrella apps:
    flux_core/           OTP: L2 gen_statem, L3 router, link supervision, service lifecycle
    flux_native/         Rust NIFs (rustler): CRC-16/X-25, callsign codec, AX.25/KISS framer
    flux_channel/        channel behaviour + KISS(serial/TCP), AXUDP/AXIP drivers
    flux_client/         reference terminal + CLI (a modern flextalk)
  sidecar/
    win_compat/          Rust (Windows only): legacy-client compatibility daemon
  test/
    vectors/             golden input→output vectors (protocol facts) = the acceptance gate
```

## License

**BSD 3-Clause** — see [`LICENSE`](LICENSE). (Copyright line currently reads *"The FluxNet Authors"* —
substitute your name/callsign before publishing if you prefer a personal attribution.)

## Interoperability & provenance

FluxNet is a **clean-room** implementation. It interoperates with existing AX.25 networks by
implementing the **public AX.25 protocol** (an open specification). It contains only original work
and public-protocol facts; it carries no proprietary source, binaries, or disassembly of any prior
implementation. See the clean-room note in [`docs/architecture.md`](docs/architecture.md).
