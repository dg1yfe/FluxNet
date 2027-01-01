# FluxNet distribution (`dist/`)

The authoritative answer to **"which file goes where."** One command stages a
**self-contained bundle** — a single directory that carries everything FluxNet
needs — into `dist/out/`. Copy that directory (or its tarball/zip) to the target
machine, edit `station.toml`, and run it. Nothing else installs there: the Erlang
runtime and all native code are inside the bundle — on Windows that includes the
**MSVC runtime DLLs** (`VCRUNTIME140*.dll`, `MSVCP140.dll`) shipped next to
`beam.smp.dll`, so a clean box needs no Visual C++ redistributable.

- **Linux / macOS:** `dist/build.sh`
- **Windows:** `dist/build.ps1`

**The version.** One file sets it: `VERSION` at the umbrella root, e.g.
`26-12-01-rc.1`. The scheme is `YY-MM-NN[-pre]`: the year, the month, the
release's number in that month, and `-rc.N` for a release candidate. That
string is what users see: the bundle and archive names, `fluxnet version`, the
installer's display strings, the Release title. Where a format is enforced it is
derived from it mechanically: Mix needs SemVer, so the apps' versions are
`YY.MM.N[-pre]` without leading zeros (`26.12.1-rc.1`, `version.exs`); the
installer's `VIProductVersion` needs four numbers, `YY.MM.N.0` (`26.12.1.0`,
`dist/windows/fluxnet.nsi`). A release tag is `v` + the version
(`v26-12-01-rc.1`); the release workflow refuses a tag that does not match
`VERSION`, makes it a pre-release when it contains `-rc`, and takes the text
from `dist/RELEASE-NOTES.md`. For the next release, edit `VERSION` and the
release notes.

**Downloads.** The `release` workflow (`.github/workflows/release.yml`, on a `v*` tag or by
hand) builds them on native runners and attaches them to the GitHub Release:
`fluxnet-<ver>-linux-x86_64.tar.gz`, `fluxnet-<ver>-linux-arm64.tar.gz`,
`fluxnet-<ver>-macos-arm64.tar.gz`, `fluxnet-<ver>-windows-x64.zip` and
`FluxNet-Setup-x64.exe`, plus `SHA256SUMS` with the SHA-256 checksums of them all
(`sha256sum -c SHA256SUMS --ignore-missing`). Each Linux/macOS tarball is checked by `dist/smoke-test.sh`
before it is uploaded: unpacked into a temporary directory, its launcher runs
(`version`), the runtime loads the NIF and crypto, the files and this OS's sidecars
are there, nothing Windows-only is in it, and on macOS no binary links a library
outside the bundle. There is no macOS x86_64 bundle and no `.deb`/`.pkg` yet.

Output goes to `dist/out/fluxnet-<version>-<os>-<arch>/` (plus a matching
`.tar.gz` / `.zip`). `dist/out/` is git-ignored — you build it, then ship it.

## The bundle (what a build produces)

Everything is **relative to the bundle directory**, so it runs wherever you copy
it. The run scripts resolve their own location and default `FLUXNET_CONFIG` to the
co-located `station.toml` and `FLUXNET_DATA` to `./data` (on Windows, where `data\` cannot be
written, as under `C:\Program Files`, to `%LOCALAPPDATA%\FluxNet\data`).

### Linux / macOS — `fluxnet-<ver>-<os>-<arch>/`

```
fluxnet/            the BEAM daemon (station + web console): Erlang runtime + flux_native NIF
station.toml        your config (edit this)
start  stop  console   relocatable run scripts  (./start runs it, foreground)
flux_rawfd          AXIP raw-socket helper (only if AXIP is used; needs privileges)
flux_as296          AATiS AS296 USB modem sidecar (only for an as296 port)
flux_tun            IP over AX.25 TUN sidecar (only with [ip])
flux_tun_helper     macOS only: the setuid utun helper (user manual §5.7)
flux_pty            host-mode pseudo-tty sidecar (only for a [[hostmode]] pty)
THIRD-PARTY-NOTICES.md
service/            systemd unit / launchd plist + install notes (always-on)
README.txt          quickstart for the target machine
VERSION             build stamp (version / os / arch / date)
```

Run it: `./start` (foreground, Ctrl-C to stop) · `./stop` · `./console` (remote
shell). For always-on, install the unit in `service/` (the `deploy/` templates).

The one-time root steps for the optional parts (AXIP's `flux_rawfd` capability or
setuid bit, the TUN device on Linux, `flux_tun_helper` and `/etc/fluxnet/tun.conf`
on macOS, the AS296 udev rule) are in the user manual, §2.4.

- **Linux:** the Erlang runtime uses the system's C library and OpenSSL. The
  release bundles are built on Ubuntu 24.04; a distribution with an older C
  library may not run them (build there with `dist/build.sh`).
- **macOS:** the Erlang runtime's NIFs may link libraries from a package manager
  (Homebrew's OpenSSL). `build.sh` copies such libraries into
  `fluxnet/lib/dylibs/`, points the binaries at them and re-signs them ad hoc, so
  the bundle runs on a Mac without Homebrew.

### Windows — `fluxnet-<ver>-windows-x64/`

```
fluxnet\            the BEAM daemon (station + web console): Erlang runtime + flux_native NIF
flux_launcher.exe   double-click launcher — starts the station hidden + tray icon
flux_flexapi.exe    FlexNet-API compatibility shim (spawned by the station)
flxapi32.dll        FluxNet's own 32-bit client DLL for FlexNet apps
flux_as296.exe      AATiS AS296 USB modem sidecar (only for an as296 port)
flux_tun.exe        IP over AX.25 TUN sidecar (Wintun; works in the service only)
wintun.dll  wintun-LICENSE.txt   WireGuard's Wintun driver DLL and its licence
THIRD-PARTY-NOTICES.md
station.toml        your config (edit this)
start.bat  stop.bat  console.bat   run scripts
service\            Windows-service (erlsrv) install notes (always-on)
README.txt          quickstart for the target machine
VERSION             build stamp
```

Run it: **double-click `flux_launcher.exe`** (starts hidden, tray icon), or
`start.bat` / `stop.bat` from a prompt. For always-on, install the service (see
`service\README.md`).

> **Minimum Windows: Windows 10 version 1511 (build 10586) / Windows Server 2016.**
> This is the Erlang/OTP floor, not ours: since OTP 26 the rewritten TTY layer calls
> `SetConsoleMode` with virtual-terminal flags that older Windows rejects, so `erl.exe`
> fails at startup (`prim_tty:init/1`, "The parameter is incorrect") on e.g. Server
> 2012 R2 — stated by the OTP team in
> [erlang/otp#8427](https://github.com/erlang/otp/issues/8427). Windows 7/8.x and XP
> cannot run the bundle. Erlang's own download pages state no runtime minimum.
> FluxNet itself has so far been tested on Windows Server 2025 x64 (CI: build + `mix test`)
> and by hand on Windows 11 x64 (installer, launcher, station; exact build not recorded).

> **Per-OS builds are not optional.** A release bundles the native Erlang runtime
> and the compiled NIF, and the sidecars are native code — so build **on** the
> target OS/arch: Linux on Linux, macOS on macOS, Windows on Windows. There is no
> cross-build.

## Two ways to run it on Windows

Both live in the same bundle; pick one — don't run both against the same station.

- **Launcher (default for a desktop):** double-click `flux_launcher.exe`. A normal
  user program — starts the station hidden, parks a flux-capacitor icon in the
  tray (open the console, start/stop). No service, no admin rights. The FluxNet
  analog of double-clicking `FLEXCTL`.
  See [`sidecar/flux_launcher/README.md`](../sidecar/flux_launcher/README.md).
- **Service (for a permanent node):** `service\README.md` registers the
  `fluxnet_fluxnet` service via `erlsrv` so it starts at boot and runs headless (or
  tick "Run as a Windows service" in the installer). `fluxnet_fluxnet` is erlsrv's
  name and the display name; the Windows service name is generated by erlsrv
  (e.g. `fluxnet01dd6d7cd4e3e3e0`), see `service\README.md`.

### Running unmodified FlexNet apps (FLEXCTL, …)

The bundle ships `flux_flexapi.exe`. Point `station.toml` at it and launch your
**existing** FLEXCTL — it finds the shim as the kernel and runs as a client with
its plugins live:

```toml
[flexapi]
executable = "C:\\...\\fluxnet-<ver>-windows-x64\\flux_flexapi.exe"
```

FluxNet ships **none** of the original FlexNet userland (`FLEXCTL.exe`, the original
`Flxapi32.dll`, `flexnet.dll`, `axroute.dll`, `iprmgr.dll`, …) — that stays your
existing install, untouched, by clean-room design. It does ship its own clean-room
`flxapi32.dll` (the client DLL FlexNet apps load). With `profile = "nt"` FluxNet owns
`Global\FlexNet Kernel`, so **the original `flexkrnl.exe` service must be stopped and
disabled** — two kernels would fight over the same objects.

**Where FlexNet apps find the DLL — `HKLM\Software\FlexNet\Home`.** Paxon and the
other (32-bit) FlexNet apps load exactly `<Home>\flxapi32.dll`, reading `Home` from the
**32-bit registry view** (`HKLM\SOFTWARE\WOW6432Node\FlexNet` on 64-bit Windows). A
`Home` in the 64-bit view only gives "DLL nicht gefunden", and a leftover FlexNet `Home`
makes them load the old DLL. The installer's "Support FlexNet apps" component sets it
(saving any previous value and restoring it on uninstall). **With the `.zip` you set it
by hand**, from an elevated prompt (note the old value first, to put it back later):

```bat
reg query "HKLM\SOFTWARE\FlexNet" /v Home /reg:32
reg add "HKLM\SOFTWARE\FlexNet" /v Home /t REG_SZ /d "C:\fluxnet\fluxnet-<ver>-windows-x64" /f /reg:32
```

(`<ver>` is the version you unpacked. `/d` is the folder that contains `flxapi32.dll`; `/reg:32` is what puts it in the view
FlexNet apps read.) Undo with `reg add … /d "<old value>" /f /reg:32`, or
`reg delete "HKLM\SOFTWARE\FlexNet" /v Home /f /reg:32` if there was none.

## The web console (`flux_web`)

**Included in the release.** The `fluxnet` release bundles `flux_web` alongside the
station, so the console serves at **`http://localhost:8080`** as soon as the daemon
is up — no extra process. In the release it reads the **running station** (the
`FluxWeb.Source.Station` source); a standalone `mix` console still shows canned
demo data. Bind it elsewhere with `FLUX_WEB_PORT` (default `8080`, localhost-only).

Assets are served straight from the bundled app/deps (no bundler step): `app.css`
/`app.js` from `flux_web`'s `priv/static`, and the Phoenix/LiveView JS from the
`phoenix` / `phoenix_live_view` deps — all packaged into the release.

## Building a bundle

From the umbrella root, on the target OS:

```console
# Linux / macOS
$ dist/build.sh
# → dist/out/fluxnet-<ver>-linux-x86_64/  (+ .tar.gz)
```

```powershell
# Windows (a shell where mix + cargo work)
PS> dist\build.ps1
# → dist\out\fluxnet-<ver>-windows-x64\  (+ .zip)
```

Each script: builds `MIX_ENV=prod mix release`, builds that OS's sidecars, copies
in `station.toml.example` → `station.toml`, the run scripts and the service
template, writes `VERSION`, and packs an archive. Then copy the directory (or the
archive) to the target and follow its `README.txt`.

## Windows installer (`FluxNet-Setup-x64.exe`)

An optional NSIS installer wraps the Windows bundle in a click-through setup
(`dist/windows/fluxnet.nsi`). It installs to `C:\Program Files\FluxNet\` with a
components page offering **Tier 1 — Windows service** (registers `fluxnet_fluxnet`
— the display name; the Windows service name is erlsrv-generated — via `erlsrv` with `FLUXNET_CONFIG`/`FLUXNET_DATA` in the service's own environment,
starts it now and after every boot (delayed automatic start with restart on failure); an upgrade or uninstall stops and removes the old
service first) and/or **Tier 2 —
tray launcher** (Start-Menu/Desktop shortcuts, optional start-at-login), keeps
`station.toml`/`data\` across upgrades and uninstall, and adds an Add/Remove-Programs
uninstaller. When it detects an existing FlexNet install it also pre-checks
**"Import my FlexNet config"** — that runs the release's `FluxCore.FlexNetImport`
(via `eval`) to read `HKLM\SOFTWARE\WOW6432Node\FlexNet\Drv32` (the 32-bit view a
32-bit FlexNet writes to on 64-bit Windows) or else `HKLM\SOFTWARE\FlexNet\Drv32`, and
seed `station.toml` from your FlexNet channels (never overwriting an existing config).
The detection and the importer check both views, and also the installing user's
UAC *VirtualStore* copy of the key (where a FlexNet that was only ever configured
without admin rights keeps its channels and `Home`, see below).

**"Support FlexNet apps (Paxon, flextalk, ...)"** (off by default, pre-checked when
FlexNet is detected) appends a `[flexapi]` section to `station.toml` so the station
runs the FlexNet-API server (`flux_flexapi.exe`). Without it a FlexNet app finds no
server ("Kernel nicht geladen"). The profile is `nt` when the service component is
also chosen (Global\ names, session 0) and `legacy` otherwise (the tray/desktop
station, in your session). See [user manual §6.4](../docs/user-manual.md#64-flexnet-apps-and-the-flexapi-profile)
for what the profiles mean, and `sidecar/flux_flexapi/README.md` for the namespace
rules. An existing `[flexapi]` section is left untouched. The station-only default
(no component) runs no shim.

#### Upgrading: the FlexNet-API shim and the service

On an upgrade, "Support FlexNet apps" starts ticked when the existing `station.toml` already has a
`[flexapi]` section. If you tick **"Run as a Windows service"**, the installer sets that section's
`profile` to `"nt"`, the profile the service needs in session 0 (Global\ names). A fresh service
install writes the same. It replaces a `profile` line that is not already `"nt"`, or adds one, and
logs the old line in the installer's details. The rest of `station.toml` is left as it is.

Unticking the service on a later upgrade does **not** switch the profile back; `nt` is the norm. If
you then run the station from the tray without admin rights, set `profile = "legacy"` in
`station.toml` yourself, otherwise FlexNet apps report "Kernel nicht geladen". What the two profiles
are, and the exact lines: [user manual §6.4](../docs/user-manual.md#64-flexnet-apps-and-the-flexapi-profile).

#### FlexNet apps still loading the old `flxapi32.dll`

When an old FlexNet was configured **without** admin rights, Windows saved
its settings in that user's UAC *VirtualStore*, including a copy of
`HKLM\Software\FlexNet\Home`. For that user the copy wins over the real value,
so a FlexNet app run without admin rights keeps loading the **old**
`flxapi32.dll` (measured on Windows 11). "Support FlexNet apps" fixes this for
the user who runs the installer: it saves that user's VirtualStore `Home`, removes
it, and the uninstaller restores it. It **cannot** reach other users'
VirtualStores. Each of them runs, once, in a normal (non-admin) command prompt:

```console
> reg delete "HKCU\Software\Classes\VirtualStore\MACHINE\SOFTWARE\WOW6432Node\FlexNet" /v Home /f
```

#### An AATiS AS296 modem

The bundle and the installer include `flux_as296` (`.exe`), the AS296 USB modem sidecar. An
`as296` `[[port]]` (user manual §5.5) spawns it; "Import my FlexNet config" creates that port from
an `as296.dll` channel. It uses Windows' own HID driver, so no driver install or WinUSB swap is
needed.

**Do not run FlexNet with `as296.dll` and a FluxNet AS296 port at the same time.** Both can open the
modem, and they would corrupt each other's traffic. FluxNet warns when an original FlexNet kernel is
running; `refuse_on_flexnet = true` in the port makes it refuse to open the modem instead.

#### FlexNet apps that bring their own `flxapi32.dll` (flextalk, maybe TNC32)

`Home` only reaches apps that load `<Home>\flxapi32.dll` themselves, as Paxon
does. An app **linked against** `FLXAPI32.dll` (it is in its import table)
gets it from the normal Windows DLL search order, which tries the **app's own
directory first**. A flextalk sitting in an old FlexNet directory therefore
keeps loading the original `FLXAPI32.dll` next to it, whatever `Home` says
(measured on Windows 11 with flextalk 2000). TNC32 is probably the same
(not verified). The original DLL then looks for the original kernel and
reports it as not loaded.

To point such an app at FluxNet, do **one** of these in the app's directory
(close the app first):

- **Rename the old DLL** there, e.g. `FLXAPI32.dll` → `FLXAPI32.dll.orig`, and
  make sure the app finds FluxNet's copy some other way: copy
  `C:\Program Files\FluxNet\flxapi32.dll` into the directory (see below), or
  put `C:\Program Files\FluxNet` on the `PATH`. Renaming alone is not enough,
  because `Home` is not part of the DLL search order.
- **Copy FluxNet's `flxapi32.dll` next to the app**, replacing the old one
  (keep the original as `FLXAPI32.dll.orig`). This is the simplest fix. Repeat
  the copy after a FluxNet upgrade.

To go back, delete the copied DLL and rename `FLXAPI32.dll.orig` back.
Windows file names are case-insensitive, so `FLXAPI32.dll` and `flxapi32.dll`
are the same file.

#### Command-line options

| option | effect |
|---|---|
| `/S` | silent install: no pages, the default component selection (NSIS built-in) |
| `/FLEXAPPS` | select **"Support FlexNet apps"** even when no FlexNet is detected |
| `/NOFLEXAPPS` | deselect it even when FlexNet is detected |
| `/D=<dir>` | install directory (NSIS built-in; must be the **last** option, no quotes) |

A silent install on a PC without FlexNet leaves "Support FlexNet apps" off, so
it writes no `[flexapi]` and no `HKLM\Software\FlexNet\Home`. For a silent
install that runs FlexNet apps:

```console
> FluxNet-Setup-x64.exe /S /FLEXAPPS
```

The options also work for an interactive install: they set the initial ticks on
the components page.

The copy-and-run `.zip` remains the portable/advanced option.

Build it (needs the staged bundle; `makensis` runs on Windows *or* Linux):

```console
$ VER=$(cat VERSION)
$ makensis -DVERSION="$VER" -DARCH=x64 \
    -DSRCDIR="dist/out/fluxnet-$VER-windows-x64" -DLICENSE="LICENSE" \
    dist/windows/fluxnet.nsi          # → FluxNet-Setup-x64.exe
```

CI does this automatically: `.github/workflows/release.yml` (on a `v*` tag or
manual dispatch) builds the bundle on a Windows runner, runs `makensis`, and
attaches `FluxNet-Setup-x64.exe` + the `.zip` to the GitHub Release.

> **Unsigned.** SmartScreen will show *"unknown publisher"* (click **More info**,
> then **Run anyway**). Sign later with a code-signing cert — free for open source via
> **SignPath** or **Azure Trusted Signing** — to remove the warning.
