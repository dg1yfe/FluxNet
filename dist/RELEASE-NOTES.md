# FluxNet 26-12-01-rc.5 (release candidate)

**Install guides:** [English](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.5/docs/install-guide.en.md)
· [Deutsch](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.5/docs/install-guide.de.md):
download, install, configure and run FluxNet, step by step.

## First success on real TNC hardware

A tester ran rc.4 with **6PACK on a TNC2C** (9600 bit/s, Linux) and confirmed:

- receiving, transmitting and digipeating (with `txd = 25`, see "New"),
- recovery after the TNC was switched off and on again,
- recovery after the USB cable was pulled and plugged in again.

**Not confirmed yet:** a connect over radio, other TNCs and firmware, and any KISS TNC. Thank you,
and please keep the reports coming.

## Windows: please use the new installer

The installer of rc.4 and earlier started Windows tools (`cmd`, PowerShell, `sc`, `taskkill`) by
name only, **with administrator rights**. Windows then looks for them first in the folder the setup
program is in, often Downloads. **A program of that name put there by someone else would have run as
administrator.** In our test the rc.4 installer ran such planted programs and the new one did not.
We know of no case in real use.

Delete old installer files. Update by running the new installer over your installation; that also
replaces the uninstaller.

## Fixed

**Nodes**

- **(X)Net neighbours: no routes were exchanged.** The link came up, but FluxNet did not understand
  (X)Net's greeting and dropped it. It understands it now, and no longer drops a neighbour link on
  messages out of turn. **Whether routes then arrive from a real (X)Net is not confirmed:** in one
  report the neighbour still sent none once its greeting was accepted, and we don't know why.
- On a connection through your node, data could be acknowledged and then thrown away when the other
  side had gone. The sender is now asked to wait instead.
- One unreadable entry from a neighbour cost its whole route list.

**Windows**

- The service did not start after a reboot.
- A station that did not start said nothing. The tray launcher now shows why, and the reason is in
  `last-error.txt`.
- "Edit station.toml" could not save the file.
- With the node enabled, FlexNet programs such as Paxon could not connect to a neighbour node, or to
  anything behind it. (Checked with a test program, not yet with Paxon itself.)
- A tray station installed under `C:\Program Files` kept no data (heard list, IP routes changed in
  the console).
- Installer: component names were cut off. Uninstalling now also removes FluxNet's firewall rules.

**All systems**

- The web console showed no links, no transport or peer for most ports, every port as "up" and an
  empty node line.
- A failing add-on (FlexNet programs, IP over AX.25, host mode, AS296 helper) or a web console port
  already in use stopped the whole station. Now the ports and the node keep running, FluxNet warns
  once and tries the add-on again.
- Linux service: an error in the log at every `systemctl stop` or `restart`.
- A busy computer could take in more frames than the receive limit.

## New

- **6PACK TX delay:** without `txd` it is now **250 ms at every bit rate** (before: 160 ms at 4800
  and 120 ms at 9600 bit/s). 100 ms was too short for one receiver at 9600 bit/s.
- **Tray menu:** "Edit station.toml".
- **Compared with a FlexNet node again** (over AXUDP on a test bench): after restarts and cut
  connections, and when both nodes call at once, the link and the routes come back (one rare
  exception over the internet, see the known issues).

## What to check when updating

- **TX delay (6PACK):** a `txd` you set yourself is still used. If it is below 25 and others don't
  decode you, set 25 or remove the line. This also applies to a `txd` that the import of your old
  FlexNet settings wrote.
- **Windows service:** it now starts some minutes after boot (4 to 11 in our test machines). Update
  with "Run as a Windows service" ticked. If you registered the service by hand (ZIP), see step 4 in
  `service\README.md`.
- **Windows tray station under Program Files:** its data is now in `%LOCALAPPDATA%\FluxNet\data`
  (type that into the Explorer's address bar).
- **Windows, service and tray launcher:** while the service runs, the launcher starts no second
  station. In the minutes before it, the launcher asks first.
- **`last-error.txt`** next to `station.toml` (or in `%LOCALAPPDATA%\FluxNet`) says why a start
  failed, or what a running station is missing. Look there after updating.
- **Linux service:** copy the new `service/fluxnet.service` to `/etc/systemd/system/` again, then
  `sudo systemctl daemon-reload`.
- **FlexNet programs:** the station and `flux_flexapi` must come from the same release. The Windows
  installer takes care of this. With the ZIP, check that `executable` under `[flexapi]` and the
  registry value `Home` point to the new folder.
- **Coming from rc.2 or rc.3?** Some settings changed their meaning in rc.4. Read
  [updating](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.5/docs/install-guide.en.md#8-updating-and-uninstalling)
  first.

## What is in it

FluxNet is a 64-bit AX.25 packet-radio station, router and node for Linux, macOS and Windows.

- **Transports:** KISS over TCP and serial (with RMNC or SMACK checksum), 6PACK, AXUDP, raw AXIP
  and the AATiS AS296 USB modem. Several ports can run at once.
- **Connections and node:** AX.25 links (modulo 8), digipeating, routing between nodes and an
  optional node that others connect to.
- **DAMA and channel access:** DAMA master and slave, shared transmitter, port mode letters.
- **IP over AX.25**, with routes you can edit while the station runs.
- **FlexNet programs on Windows** such as Paxon, through an optional add-on.
- **Host mode** for terminal programs such as TNT, over TCP or a pseudo-terminal.
- **Web console:** ports, links, node, monitor, IP routes and trace.

## Downloads and getting started

| File | For |
|---|---|
| `FluxNet-Setup-x64.exe` | Windows 10/11 x64 installer (service and/or tray launcher) |
| `fluxnet-26-12-01-rc.5-windows-x64.zip` | Windows x64 portable folder |
| `fluxnet-26-12-01-rc.5-linux-x86_64.tar.gz` | Linux on 64-bit PCs |
| `fluxnet-26-12-01-rc.5-linux-arm64.tar.gz` | Linux on 64-bit ARM (e.g. Raspberry Pi 4/5, 64-bit OS) |
| `fluxnet-26-12-01-rc.5-macos-arm64.tar.gz` | macOS on Apple silicon |
| `SHA256SUMS` | SHA-256 checksums of the five packages |

- **Windows:** run the installer, or unpack the zip and start `flux_launcher.exe`. Put your own
  callsign and transports in `station.toml`.
- **Linux / macOS:** unpack the tarball, edit `station.toml`, and run `./start`. Optional parts
  (AXIP, IP over AX.25, the AS296 on Linux) need a one-time step as root, see the install guide.

## Known limitations

- **(X)Net** neighbours are not confirmed with a real (X)Net.
- **Path queries** between nodes are not answered, so users of a neighbouring node see no path to or
  through yours.
- **Radio:** little has been tried. No KISS TNC, no connect over radio, no node and no DAMA on
  radio. Apart from 6PACK, the field reports from radio are for the AS296 modem (receive,
  transmit, digipeating).
- The Windows fixes were tried in Windows 11 virtual machines with test builds, not yet with the
  released installer and not on a real PC.
- The programs are not signed: Windows and macOS warn you. The Linux packages are built on
  Ubuntu 24.04. No Intel Mac package. No raw AXIP on Windows.

The full list: [known issues](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.5/docs/known-issues.md).

## License

FluxNet is released under the BSD 3-Clause License (`LICENSE`). Bundled third-party components
and their licences are listed in `THIRD-PARTY-NOTICES.md`.
