# FluxNet

**A modern, cross-platform AX.25 packet-radio stack — bridging packet radio's past to the present.**

FluxNet is a clean, from-scratch implementation of the classic AX.25 packet-radio protocol stack,
router and node — the kind of software that ran amateur-radio networks for decades — rebuilt for
64-bit Windows, Linux and macOS on a runtime designed for exactly this job.

The name is a nod to the **flux capacitor**: it's what makes packet radio time-travel possible,
carrying a 1990s protocol into the present without losing interoperability with the stations,
networks and even the original client applications that are still on the air.

> **Status: KISS-first vertical slice in progress.** The `mix` umbrella is up and the native
> primitives are live as Rust NIFs — **CRC-16/X-25** (AX.25 FCS), the **callsign codec**
> (`build_call`/`strcall`), and **KISS framing + SMACK checksum** — all green against the golden
> vectors (`mix test`, **160 cases** via the Elixir⇄Rust boundary). Next: a minimal L2 `gen_statem`
> and the KISS channel (serial + TCP) → one real QSO. See [`docs/architecture.md`](docs/architecture.md)
> and [`docs/decisions.md`](docs/decisions.md).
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
