# FluxNet 26-12-01-rc.4 (release candidate)

**Install guides:** [English](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.4/docs/install-guide.en.md)
· [Deutsch](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.4/docs/install-guide.de.md):
download, install, configure and run FluxNet, step by step.

## Please update

rc.4 fixes serious problems of rc.2 and rc.3. This is what you may have seen.

**rc.2 and rc.3:**

- A TNC or soundmodem with two radios: a station heard on one radio is answered on the other.
- A link over the internet is dropped after a short silence, about 1.5 seconds.
- A lost frame is not sent again while data flows the other way. The transfer stalls.
- AXIP on macOS: now and then a port hears nothing and keeps the computer busy. IP over AX.25
  on macOS had the same weakness.

**rc.3, nodes:**

- After a restart, the link between two nodes with `node_ssid` does not come back.
- A node with `node_ssid` next to one without: both repeat their link setup without end.
- On connections through the node, the end of a transfer is lost.
- Static routes that point at each other send one beacon round and round and flood the channel.

**rc.2 only (fixed since rc.3):**

- Two neighbouring FluxNet nodes send each other greetings and error texts without end.
- A mistyped callsign in `FIND` can bring down the node.

**Also fixed:** a TNC over TCP that stops reading no longer hangs the port. A port that had to
be restarted is heard by the node again. DAMA links no longer hang for good.

## New

- **Several radios on one TNC** (KISS and 6PACK): one `[[port]]` per radio, each with its own
  `channel`. Not tried on a real TNC with several radios.
- **6PACK TX delay:** a port without `txd` now gets one that fits its `baud` (250 ms at 1200,
  160 ms at 4800, 120 ms at 9600 bit/s).
- **"Please wait" (RNR):** when a FlexNet program or a host-mode terminal stops reading, or the
  next link of a connection through your node is slow, FluxNet asks the sending station to wait.

## What to check when updating

- **`channel` on a KISS port now counts.** Before, it was ignored. A port with `channel = 1` now
  hears radio 1 only. Without `channel` it hears radio 0 only.
- **Two `[[port]]`s on one device or one TCP connection need different channels.** Otherwise the
  second one is left out.
- **`baud` under `[transport]` now counts** (6PACK).
- **6PACK without `txd`:** the TX delay and the waits before sending are longer. A `txd` you set
  is used as before. If you copied `txd = 0` from an old example, remove the line.
- **An unknown `type` or `crc` skips the port** with a warning in the log. So does a serial port
  without `serial`. If it was your only port, the station runs without one: read the log.
  `crc = "SMACK"` or `"RMNC"` in capitals now takes effect; before, it was ignored.
- **Callsigns are now checked.** A mistyped `mycall`, `[node] call` or `[ip] call` stops the start;
  the message names the key. A bad callsign in a list (routes, neighbours, `path`, host mode)
  skips that entry with a warning in the log.
  This includes a callsign with more than 6 characters before the SSID: rc.3 accepted such a
  `mycall` silently. Check yours before updating.
- **macOS and Linux: replace the helper programs** (`flux_rawfd`, `flux_tun_helper`) with the new
  ones and repeat their root setup. This includes copies you keep in another place.
- **FlexNet programs:** the station and `flux_flexapi` must come from the same release. The
  Windows installer takes care of this. With the ZIP, check that `executable` under `[flexapi]`
  and the registry value `Home` point to the new folder.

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
- **Web console:** ports, links, monitor, IP routes and trace.

## Downloads and getting started

| File | For |
|---|---|
| `FluxNet-Setup-x64.exe` | Windows 10/11 x64 installer (service and/or tray launcher) |
| `fluxnet-26-12-01-rc.4-windows-x64.zip` | Windows x64 portable folder |
| `fluxnet-26-12-01-rc.4-linux-x86_64.tar.gz` | Linux on 64-bit PCs |
| `fluxnet-26-12-01-rc.4-linux-arm64.tar.gz` | Linux on 64-bit ARM (e.g. Raspberry Pi 4/5, 64-bit OS) |
| `fluxnet-26-12-01-rc.4-macos-arm64.tar.gz` | macOS on Apple silicon |
| `SHA256SUMS` | SHA-256 checksums of the five packages |

- **Windows:** run the installer, or unpack the zip and start `flux_launcher.exe`. Put your own
  callsign and transports in `station.toml`.
- **Linux / macOS:** unpack the tarball, edit `station.toml`, and run `./start`. Optional parts
  (AXIP, IP over AX.25, the AS296 on Linux) need a one-time step as root, see the install guide.

## Known limitations

- **No KISS or 6PACK TNC has been confirmed on real hardware.** The one report from radio is for
  the AS296 modem (receive, transmit, digipeating at 9600 bit/s). Nothing new in this release has
  been tried on radio.
- 6PACK, KISS and host mode were tested with TNC3 firmware in an emulator, before the last link
  fixes.
- Links between nodes were compared with an original FlexNet node over AXUDP before the last
  fixes. They have not been compared again.
- DAMA has been checked over the internet (AXUDP) and in simulation, not on radio.
- The programs are not signed: Windows and macOS warn you. The Linux packages are built on
  Ubuntu 24.04. No Intel Mac package. No raw AXIP on Windows.

The full list: [known issues](https://github.com/dg1yfe/FluxNet/blob/v26-12-01-rc.4/docs/known-issues.md).

## License

FluxNet is released under the BSD 3-Clause License (`LICENSE`). Bundled third-party components
and their licences are listed in `THIRD-PARTY-NOTICES.md`.
