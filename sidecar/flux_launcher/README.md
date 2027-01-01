# flux_launcher — FluxNet Windows tray launcher

**Start FluxNet by double-clicking it.** No service, no console window, no admin
rights — the FluxNet analog of double-clicking `FLEXCTL`.

On Windows, FluxNet's default deployment is a **service** (Tier 1): it starts at
boot and runs headless. That is the right model for a permanent node, but it is
heavyweight for someone who just wants to *run the station while they're at the
desk*. This launcher is that lighter path (**Tier 2**): a normal user program that
lives in the notification area and drives the station on demand.

## What it does

Double-clicking `flux_launcher.exe`:

1. starts the station — the BEAM release staged beside it — **hidden** (no console
   window; `fluxnet\bin\fluxnet.bat start` with `CREATE_NO_WINDOW`), and
2. parks a **flux-capacitor icon** in the system tray.

From the tray icon:

| Action | Effect |
|---|---|
| **double-click** | open the web console (`http://localhost:8080`) |
| **Open Console…** | same |
| **Start Station** | run `start.bat` (idempotent — safe if already running) |
| **Stop Station** | run `stop.bat` |
| **Edit station.toml** | open it in Notepad, with administrator rights (UAC) if it cannot be saved without |
| **Quit Launcher** | remove the tray icon **only** — the station keeps running |

If the station ends with an error, a message box shows why: the text the station wrote to
`last-error.txt` (next to `station.toml`, else in `%LOCALAPPDATA%\FluxNet`). With no text on
file, it says to run `start.bat` in a command window, unless the console on port 8080 answers
(then another station, the service, runs already).

While the station runs, a warning it writes to the same file (an extra such as the FlexNet API
failed; the station runs without it) is shown once in a warning box.

> **Quit ≠ Stop.** Quitting the launcher leaves the station up (service-like), so
> closing the tray never silently drops your links. Use **Stop Station** to actually
> take it down.

`flux_launcher.exe --edit-config` only opens the config that way, without a tray icon; the
installer's "Edit station.toml" shortcut uses it. The file is not made writable for ordinary
users: it names programs that the service (LocalSystem) starts.

## Where it lives

Inside a distribution bundle (built by `dist/build.ps1`; see
[`dist/README.md`](../../dist/README.md)):

```
fluxnet-<ver>-windows-x64\
  flux_launcher.exe     ← this program (double-click target)
  start.bat  stop.bat   run wrappers (set FLUXNET_CONFIG → the co-located toml)
  fluxnet\              the BEAM release  (bin\fluxnet.bat, erts-*\, lib\, …)
  flux_flexapi.exe      the FlexNet-API shim  (spawned by the station)
  station.toml          config
```

Everything is resolved **relative to its own exe**, so the folder can live
anywhere. Start/Stop prefer the sibling `start.bat`/`stop.bat` (which point at the
co-located `station.toml`); if those aren't present it falls back to running
`fluxnet\bin\fluxnet.bat` directly.

## The icon

The flux-capacitor icon is **generated procedurally** by `build.rs` (pure Rust: the
three glowing ⅄ spokes, end bulbs and core drawn into RGBA, encoded as a multi-size
`.ico` via the `ico` crate) — there is **no binary asset in the repo**. The same
build writes a `flux_capacitor.png` preview into `OUT_DIR` for eyeballing, and
embeds the `.ico` as the exe's resource on Windows via `winresource`.

## Build

Windows-only at runtime; compiles anywhere (the non-Windows binary is a stub that
prints a note, so CI and cross-checks stay green).

```powershell
cargo build --release --manifest-path sidecar\flux_launcher\Cargo.toml
# → target\release\flux_launcher.exe  (copy it next to fluxnet\)
```

Cross-check the Win32 FFI from another OS:

```sh
rustup target add x86_64-pc-windows-gnu
RUSTFLAGS="-D warnings" cargo check --target x86_64-pc-windows-gnu \
  --manifest-path sidecar/flux_launcher/Cargo.toml
```

## Notes / limits

- It shells out to `fluxnet.bat`; it does **not** embed or supervise the BEAM. The
  station's own lifecycle (crash handling, restart) is the release's job.
- "Start" is fire-and-forget — the launcher doesn't yet reflect *live* running state
  in the icon/tooltip (a future refinement: poll the console port and grey the icon
  when the station is down).
- One tray icon per launcher instance; running it twice just re-issues `start`.
