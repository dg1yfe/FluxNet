# FluxNet distribution (`dist/`)

The authoritative answer to **"which file goes where."** This directory documents
the deployed layout and stages the built artifacts into `dist/out/<os>/` (which is
git-ignored — you build it, then zip/install it).

## The artifacts (what gets built)

| Artifact | Built by | Platform(s) | What it is |
|---|---|---|---|
| **`fluxnet/`** (a release tree) | `MIX_ENV=prod mix release` | **per-OS** (build on the target) | the BEAM daemon: `flux_station` + `flux_core` + `flux_channel` + the `flux_native` NIF, **with a bundled Erlang runtime** (no Erlang install needed) |
| **`flux_flexapi.exe`** | `cargo build --release` in `sidecar/flux_flexapi` | **Windows** | the FlexNet-API drop-in shim (the station spawns it as a Port) |
| **`flux_launcher.exe`** | `cargo build --release` in `sidecar/flux_launcher` | **Windows** | double-clickable tray launcher (optional; Tier 2 — instead of the service) |
| **`flux_rawfd`** | `cargo build --release` in `sidecar/flux_rawfd` | **Linux/macOS** | the AXIP raw-socket helper (only if you use AXIP) |
| **`station.toml`** | you write it | all | the station config (callsign, transport, `[node]`, `[flexapi]`, …) |
| service unit | `deploy/` | per-OS | `systemd` / `launchd` / Windows `erlsrv` |

> **Per-OS builds are not optional.** A BEAM release bundles the Erlang runtime and
> the compiled NIF, and the shim is native code — so the **Windows** artifacts must
> be built **on Windows**, Linux on Linux, macOS on macOS. You cannot cross-build them.

## Deployed layout — Windows (drop-in)

```
C:\Program Files\FluxNet\
  fluxnet\              the BEAM release  (bin\fluxnet.bat, erts-*\, lib\, releases\)
  flux_flexapi.exe      the FlexNet-API shim  (spawned by the station; not launched by hand)
  flux_launcher.exe     optional double-click launcher (Tier 2 — see below)
  station.toml          config — must set  [flexapi] executable = "...\flux_flexapi.exe"
```

**Left completely unchanged** (the operator's *existing* FlexNet install — FluxNet
ships none of it, by clean-room design):

```
C:\FlexNet\ (wherever it is)   FLEXCTL.exe · Flxapi32.dll · flexnet.dll ·
                               flxtrace.dll · axroute.dll · iprmgr.dll · …
```

FluxNet owns `Global\FlexNet Kernel`; the operator launches their own **FLEXCTL**,
which finds the shim as the kernel and runs as a client with its plugins live.
**The original `flexkrnl.exe` service must be stopped and disabled** — two kernels
would fight over the same objects.

### Two ways to run it on Windows

- **Tier 1 — service** (default for a permanent node): FluxNet starts at boot and
  runs headless via `erlsrv`. Set up once; always on.
- **Tier 2 — `flux_launcher.exe`** (for "run it while I'm at the desk"): a normal
  user program — **double-click to start the station hidden**, with a flux-capacitor
  tray icon to open the console or stop it. No service, no admin rights. The FluxNet
  analog of double-clicking `FLEXCTL`. See
  [`sidecar/flux_launcher/README.md`](../sidecar/flux_launcher/README.md).

  Pick one — don't run both against the same station.

## Deployed layout — Linux / macOS

```
/opt/fluxnet/
  fluxnet/              the BEAM release
  station.toml          config
  flux_rawfd            AXIP helper (only if AXIP is used; needs cap_net_raw / setuid-root)
```

Plus the service unit from `deploy/` (systemd / launchd). No shim (Windows-only) and
no FlexNet userland — the UI here is the **web console** (below), in a browser.

## The web console (`flux_web`)

Not yet in the `fluxnet` release (it's a separate umbrella app). Two choices when we
want it in the install:
- add `flux_web` to the release `applications` in the root `mix.exs` (one release,
  daemon + console together), or
- ship a second release for it.

## Staging into `dist/out/`

`dist/build.sh` (Linux/macOS) assembles the current-OS tree into `dist/out/<os>/`:
builds the release + `flux_rawfd`, drops in `station.toml.example` and the service
unit. On **Windows**, the equivalent steps (a `build.ps1` is the natural companion):

```powershell
$env:MIX_ENV="prod"; mix release
cargo build --release --manifest-path sidecar\flux_flexapi\Cargo.toml
cargo build --release --manifest-path sidecar\flux_launcher\Cargo.toml   # optional (Tier 2)
# copy _build\prod\rel\fluxnet, target\release\flux_flexapi.exe,
#      target\release\flux_launcher.exe, station.toml into dist\out\windows\
```

`dist/out/` is git-ignored; zip it (or feed it to an installer — see the parent
brief) for distribution.
