# FluxNet: Installation and Setup Guide

*For radio amateurs who want to get a packet-radio station running. Release candidate 26-12-01-rc.5.*

[Deutsche Version](install-guide.de.md)

This guide takes you from the download to a working station. You do not need to be a programmer. Where something is not yet documented or not yet tested, the guide says so plainly.

## Contents

1. [What FluxNet is and what you need](#1-what-fluxnet-is-and-what-you-need)
2. [Download and check](#2-download-and-check)
3. [Installation](#3-installation)
   - [Windows (installer)](#31-windows-with-the-installer)
   - [Windows (portable ZIP)](#32-windows-portable-zip)
   - [Linux](#33-linux)
   - [macOS](#34-macos)
4. [First configuration (`station.toml`)](#4-first-configuration-stationtoml)
5. [The web console](#5-the-web-console)
6. [Using FluxNet](#6-using-fluxnet)
7. [Optional features](#7-optional-features)
8. [Updating and uninstalling](#8-updating-and-uninstalling)
9. [Troubleshooting](#9-troubleshooting)
10. [Known limitations of this release candidate](#10-known-limitations-of-this-release-candidate)

---

## 1. What FluxNet is and what you need

**FluxNet** is a 64-bit packet-radio station, router and node for Windows, Linux and macOS. It speaks AX.25, the standard packet-radio protocol, and implements FlexNet protocols. Selected forwarding, command and neighbour exchanges have been verified against a live FlexNet node over AXUDP. Legacy FlexNet Windows programs (for example Paxon) can run on it. Terminal programs written for a TNC (for example TNT) can attach to it as if it were a TNC.

A few terms you will meet:

- **AX.25**: the protocol that packet radio uses on the air.
- **TNC**: a "terminal node controller", the modem box between computer and radio. A soundcard program such as Direwolf can play the same role (a "soft modem").
- **KISS**: a simple way for the computer to hand raw packets to a TNC or soft modem, over a serial cable or over a TCP connection.
- **AXUDP**: AX.25 packets sent over the internet inside UDP datagrams. It links you to partner stations without a radio.
- **Port**: one connection of the station to the outside world, for example "the TNC on COM3" or "the internet link to DB0ABC". A station can have several.

**What you need**

| | Requirement |
|---|---|
| Windows | Windows 10 version 1511 or later, 64-bit (also Windows Server 2016 or later). Windows 7 and 8.x cannot run it. |
| Linux | A current 64-bit distribution on x86_64 or arm64 (for example a Raspberry Pi 4/5 with a 64-bit system). The downloads are built on Ubuntu 24.04 and use the system's C library and OpenSSL, so a much older distribution may not run them. |
| macOS | Apple Silicon (M1 or later). There is no bundle for Intel Macs. |
| A way onto the air or the net | A KISS TNC (serial), a soft modem such as Direwolf (KISS over TCP), an AATiS AS296 USB modem, or just an internet connection for AXUDP links. |

FluxNet needs no other software: the runtime is inside the download.

---

## 2. Download and check

1. Open the releases page of the project: <https://github.com/dg1yfe/FluxNet/releases>
2. Open release **26-12-01-rc.5** (it is marked as a pre-release) and download **one** file:

| Your system | File |
|---|---|
| Windows, with installer (recommended) | `FluxNet-Setup-x64.exe` |
| Windows, portable (copy and run) | `fluxnet-26-12-01-rc.5-windows-x64.zip` |
| Linux, 64-bit PC | `fluxnet-26-12-01-rc.5-linux-x86_64.tar.gz` |
| Linux, 64-bit ARM (Raspberry Pi 4/5) | `fluxnet-26-12-01-rc.5-linux-arm64.tar.gz` |
| macOS, Apple Silicon | `fluxnet-26-12-01-rc.5-macos-arm64.tar.gz` |

**Optional: check the SHA-256 checksum.** A checksum is a fingerprint of a file; if it matches the published one, the download is complete and unchanged. Each release lists the checksums of all its files in `SHA256SUMS` (from 26-12-01-rc.2 on; rc.1 has none). Download it next to your file, then:

```sh
# Linux: checks every listed file you have downloaded
sha256sum -c SHA256SUMS --ignore-missing
# macOS: compute it, then compare with the file's line in SHA256SUMS
shasum -a 256 fluxnet-<version>-macos-arm64.tar.gz
grep macos-arm64 SHA256SUMS
```

```powershell
# Windows (PowerShell): compute it, then compare with the file's line in SHA256SUMS
Get-FileHash .\FluxNet-Setup-x64.exe -Algorithm SHA256
Select-String Setup SHA256SUMS
```

`Get-FileHash` prints the value in capital letters, `SHA256SUMS` in small ones; that does not matter.

> **The binaries are not signed.** Windows SmartScreen and macOS Gatekeeper will warn you. How to continue is explained in the sections below.

---

## 3. Installation

### 3.1 Windows with the installer

1. Double-click `FluxNet-Setup-x64.exe`. The installer asks for administrator rights (the Windows security prompt).
2. **SmartScreen warning ("unknown publisher")?** Click **More info**, then **Run anyway**. This is expected: the installer is not signed yet.
3. Go through the installer pages. The installer is in English.

> **Do not run an installer of 26-12-01-rc.4 or earlier again; delete old copies.** They start Windows tools by name with administrator rights, so a program of that name lying next to the setup file (for example in Downloads) would run as administrator. Update by running the new installer over your installation, which also replaces the uninstaller.

| Page | What to do |
|---|---|
| **Welcome** | Click Next. |
| **Licence** | The licence of FluxNet is the BSD 3-Clause licence. Read it and accept. |
| **Components** | Choose what to install, see the table below. |
| **Install location** | The default is `C:\Program Files\FluxNet`. Change it only if you have a reason. |
| **Installing** | Wait until it is done. |
| **Finish** | You can tick "Open the Quick-Start (README.txt)". |

The **Components** page (hover over a line to see its description):

| Component | Ticked by default? | What it does |
|---|---|---|
| **FluxNet (required)** | always | The station itself, the tray launcher and the files for FlexNet programs. |
| **Import my existing FlexNet config** | only if the installer finds an old FlexNet on this PC | Reads the channels of your old FlexNet installation from the Windows registry and writes a starting `station.toml` from them. It never overwrites an existing `station.toml`. If the import fails, you get the normal starter file instead and a message. See the note below. |
| **Start Menu & Desktop shortcuts** | yes | Shortcuts for the launcher, the web console, "Edit station.toml" and the uninstaller. |
| **Run as a Windows service (start at boot)** | no (yes if FluxNet is already installed as a service) | FluxNet then runs in the background without a window and starts some minutes after Windows. Choose this for a permanent node or digipeater. |
| **Start the tray launcher at login** | no | Starts the tray icon when you log in. For desktop use. |
| **Support FlexNet apps (Paxon, flextalk, ...)** | no (yes if the installer detects FlexNet) | Lets unmodified FlexNet programs use FluxNet. See [section 6.2](#62-windows-flexnet-programs-such-as-paxon). |

**Where the data is** (the heard list and other things FluxNet writes down): the **service** keeps it in `C:\Program Files\FluxNet\data`. The **tray launcher** may not write there and keeps it in your own folder, `%LOCALAPPDATA%\FluxNet\data` (type that into the Explorer's address bar). So service and tray launcher have **separate data**; if you switch from one to the other, nothing is copied. The uninstaller keeps both.

**Service or tray launcher?** Pick one way of running FluxNet and do not run both against the same station. The *launcher* is for a PC at your desk: no service, no admin rights, a tray icon. The *service* is for a PC that should run on its own. IP over AX.25 on Windows works only with the service (see [section 7.2](#72-ip-over-ax25)). If the service is installed and starts by itself, the tray launcher starts no station of its own while it runs, and asks first in the minutes before: a second station would take its ports.

**About the import of an old FlexNet configuration.** The importer turns the channels it understands (6PACK, KISS, AXUDP, AS296) into ports of `station.toml`. Channels it cannot translate (soundcard, IPX, node) are written as comments for you to review; nothing is silently dropped. Treat the result as a starting point and read it through.

4. **After the installation**, edit `station.toml` (see [section 4](#4-first-configuration-stationtoml)). The Start Menu entry **Edit station.toml**, and the same entry in the tray icon's menu, open it in Notepad; Windows asks for permission first, because the file is in the install folder, `C:\Program Files\FluxNet\station.toml`, where only an administrator can save. With another editor, start it as administrator.
5. **Start FluxNet:**
   - With the service: it is started by the installer and after every boot. After a boot it takes some minutes (4 to 11 in our test machines): the service uses Windows' *delayed* automatic start, because an ordinary automatic start fails on Windows 11. If it does fail or stop at once, Windows tries three more times.
   - Without the service: use the **FluxNet** shortcut (the tray launcher). A flux-capacitor icon appears in the tray; double-click it to open the web console. Right-click offers *Open Console*, *Start Station*, *Stop Station*, *Edit station.toml* and *Quit Launcher*. Note: *Quit Launcher* only removes the icon, the station keeps running. Use *Stop Station* to stop it.

If you change `station.toml` while FluxNet runs, restart FluxNet so that it reads the file again.

### 3.2 Windows, portable ZIP

For people who do not want an installer.

1. Unpack `fluxnet-26-12-01-rc.5-windows-x64.zip` into a folder of your choice, for example `C:\fluxnet`.
2. Edit `station.toml` in that folder.
3. Double-click `flux_launcher.exe` (tray launcher), or run `start.bat` from a command prompt (`stop.bat` stops it). State is kept in the `data` folder next to it (if that folder cannot be written, for example under `C:\Program Files`, in `%LOCALAPPDATA%\FluxNet\data`). A service keeps its own `data` folder, separate from what the tray launcher uses.
4. For an always-on service without the installer, follow `service\README.md` in the folder (including its start settings). It uses the Windows tool `erlsrv` and needs an administrator command prompt.
5. For FlexNet programs without the installer you have to enter one registry value by hand, see [section 6.2](#62-windows-flexnet-programs-such-as-paxon).

### 3.3 Linux

1. Unpack the file and go into the folder:

```sh
tar xzf fluxnet-26-12-01-rc.5-linux-x86_64.tar.gz
cd fluxnet-26-12-01-rc.5-linux-x86_64
```

2. Edit `station.toml` in that folder (your callsign and your TNC; see [section 4](#4-first-configuration-stationtoml)).
3. Start it:

```sh
./start      # runs in the foreground; stop it with Ctrl-C
```

   From a second terminal, `./stop` stops it. The web console is then at <http://localhost:8080>. The station keeps its config in `station.toml` and its data in the `data` folder, both inside the bundle folder.

FluxNet runs as a normal user. **Only some optional parts need a one-time step as root**, and only if you use them:

| You use | One-time step |
|---|---|
| **AXIP** (`type = "axip"`, the older IP-protocol-93 internet link; most people use AXUDP instead) | Give the helper `flux_rawfd` its privilege: `sudo setcap cap_net_raw+ep flux_rawfd` (run inside the bundle folder). |
| **IP over AX.25** | Create a TUN device (a virtual network card) for your user, see [section 7.2](#72-ip-over-ax25). |
| **AS296 USB modem** | Add a udev rule so your user may open the modem, see [section 4.5](#45-aatis-as296-usb-modem). |
| **TNT over a pty** (see [section 6.3](#63-tnt-and-other-terminal-programs-host-mode)) | Nothing extra. |

**Run as a service (systemd).** For a station that starts at boot:

1. Put the bundle folder at `/opt/fluxnet`, where the template expects it (its launcher is then `/opt/fluxnet/fluxnet/bin/fluxnet` and its config `/opt/fluxnet/station.toml`). To keep it elsewhere, change the `/opt/fluxnet` paths in `service/fluxnet.service`.
2. Create an unprivileged account (the template names it `fluxnet`). It must be able to read `/opt/fluxnet`; its data goes to `/var/lib/fluxnet`, which systemd creates.
3. Install and start it:

```sh
sudo mv fluxnet-<version>-linux-x86_64 /opt/fluxnet
sudo useradd -r -s /usr/sbin/nologin fluxnet
sudo cp /opt/fluxnet/service/fluxnet.service /etc/systemd/system/
sudo systemctl enable --now fluxnet
```

The unit restarts FluxNet if it fails and stops it cleanly on shutdown. If your serial TNC needs group access, see [section 9](#9-troubleshooting).

### 3.4 macOS

1. Unpack the file. **Before the first start, clear the quarantine flag** that macOS puts on downloaded files. Gatekeeper blocks downloaded programs that are not notarised, and FluxNet is not:

```sh
tar xzf fluxnet-26-12-01-rc.5-macos-arm64.tar.gz
xattr -dr com.apple.quarantine fluxnet-26-12-01-rc.5-macos-arm64
cd fluxnet-26-12-01-rc.5-macos-arm64
```

2. Edit `station.toml` in that folder.
3. Start it:

```sh
./start      # foreground; Ctrl-C stops it, or run ./stop from another terminal
```

   The web console is at <http://localhost:8080>.

**One-time step as root** (only for IP over AX.25): the helper `flux_tun_helper` must be made setuid root and get a small config file. See [section 7.2](#72-ip-over-ax25). The AS296 modem needs no setup on macOS. AXIP needs `sudo chown root flux_rawfd && sudo chmod u+s flux_rawfd`.

**Run as a service (launchd).**

1. Put the bundle folder at `/opt/fluxnet`, where the template expects it, and make it yours: the service runs as you and keeps its data (`data/`) and log (`fluxnet.log`, `fluxnet.err`) there. To keep the folder elsewhere, change the `/opt/fluxnet` paths in `service/de.eligs.fluxnet.plist`.
2. Install and load it:

```sh
sudo mv fluxnet-<version>-macos-arm64 /opt/fluxnet
sudo chown -R "$USER" /opt/fluxnet
cp /opt/fluxnet/service/de.eligs.fluxnet.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/de.eligs.fluxnet.plist
```

   It runs for your user, starts at load and is restarted if it stops.

---

## 4. First configuration (`station.toml`)

FluxNet is configured with one text file, **`station.toml`**. Open it in any plain-text editor. Lines starting with `#` are comments. Everything is optional; a missing line means the default.

**Where the file lives**

| System | Location |
|---|---|
| Windows (installer) | `C:\Program Files\FluxNet\station.toml` (or the folder you chose) |
| Windows (ZIP) | next to `flux_launcher.exe` |
| Linux, macOS | inside the unpacked bundle folder; as a service, the path you set in `FLUXNET_CONFIG` |

FluxNet reads the file when it starts. After a change, restart FluxNet.

Most unknown or misspelled keys are silently ignored, so if a setting seems to do nothing, check the spelling. If the file has a syntax error, FluxNet reports a "config error" with the path and the reason.

### 4.1 Your callsign

```toml
mycall = "N0CALL-1"          # your callsign, with an SSID if you like (-1 ... -15)
```

Replace `N0CALL-1` with your own callsign. The default is `N0CALL`, which is only a placeholder. An **SSID** is the number after the dash; it lets one operator run several stations.

You can also set an outgoing digipeater path (the stations that should repeat your frames):

```toml
path = ["DB0REL-1"]
```

### 4.2 One port: examples

For a single port, a `[transport]` section is enough. Choose the example that fits you (use only one).

**a) KISS TNC on a serial port**

```toml
mycall = "N0CALL-1"

[transport]
type   = "serial"
serial = "/dev/ttyUSB0"      # Windows: "COM3"; macOS: "/dev/tty.usbserial-XXXX"
speed  = 9600                # baud rate of the serial line (default 9600)
```

Typical device names: `/dev/ttyUSB0` or `/dev/ttyACM0` (Linux), `/dev/tty.usbserial-XXXX` (macOS), `COM3` (Windows). If your TNC uses a link checksum, add `crc = "rmnc"` or `crc = "smack"`; leave it out (`"none"`) for a plain KISS TNC.

> KISS is not yet confirmed with real TNC hardware (see [section 10](#10-known-limitations-of-this-release-candidate)).

**b) KISS over TCP, for example Direwolf**

Start Direwolf first; its default KISS port is 8001 (the `KISSPORT` line in its config).

```toml
mycall = "N0CALL-1"

[transport]
type = "tcp"
host = "127.0.0.1"           # the PC where Direwolf runs
port = 8001
```

This is also what FluxNet uses if you give no `type` at all. If Direwolf restarts, FluxNet reconnects by itself.

**c) AXUDP to an internet partner**

```toml
mycall = "N0CALL-1"

[transport]
type  = "axudp"
port  = 10093                           # the UDP port FluxNet listens on here
peers = ["partner.example.net:10093"]   # who you talk to: "host:port"
```

`peers` lists the partner stations. FluxNet sends only to them and accepts packets only from them (checked by sender address and port). If you leave out the port of a peer, 93 is used. `port` is your own listening port: 93 is the standard AXUDP port but, on Linux and macOS, ports below 1024 need special privileges, so the examples use 10093. Your partner must send to the port you choose, and your firewall or router must let UDP packets to that port through.

If your partner's address changes (dynamic DNS), write the name in `peers`. FluxNet looks it up again every 5 minutes (`peer_refresh = 300`, in seconds) and uses the new address without a restart. If the name cannot be found when FluxNet starts, the port starts anyway and FluxNet tries again every 30 seconds.

**d) AATiS AS296 USB modem**

The AS296 is a self-build USB modem from AATiS (9k6 and 4k8 FSK, 1k2 AFSK). It is set up as a `[[port]]` entry (see the note on `[[port]]` below):

```toml
mycall = "N0CALL-1"

[[port]]
type    = "as296"
mode    = 0            # 0 = 9k6 both ways (default); other modes in the table below
txd9600 = 12           # transmit delays in units of 10 ms (these are the defaults)
txd4800 = 16
txd1200 = 25
```

| `mode` | Meaning |
|---|---|
| 0 | send 9600 / receive 9600 (default) |
| 1 | send 9600 / receive 1200 |
| 2 | send 1200 / receive 9600 |
| 3 | send 1200 / receive 1200 |
| 4 | send 4800 / receive 4800 (CPU 1.0b and later) |
| 5, 6 | POCSAG paging receive only (normal / inverted), no sending |

FluxNet needs no driver for the modem on Windows, and no driver swap. Linux and macOS: see [section 4.5](#45-aatis-as296-usb-modem). A field report confirms receive, transmit and digipeating with an AS296 at 9600 bit/s. The AS607 variant (`pid = 0x0607`) remains untested.

**e) 6PACK TNC**

```toml
mycall = "N0CALL-1"

[transport]
type   = "6pack"
serial = "/dev/ttyUSB0"
speed  = 9600                # baud rate of the serial line
baud   = 1200                # bit rate on the radio
# txd  = 25                  # TX delay, units of 10 ms; leave out for 25
```

A tester has confirmed 6PACK with a TNC2C at 9600 bit/s on Linux: receive, transmit, digipeating, and recovery after switching the TNC off and on or pulling the USB cable. A connect over radio is not confirmed yet.

**TX delay.** This is the pause between keying the transmitter and the data. Without `txd`, a 6PACK port uses 250 ms (`txd = 25`) at every bit rate. This rests on one report from a radio at 9600 bit/s, where 100 ms was too short and 250 ms worked; where the limit lies is not known. Set `txd` if your radio needs more or less. With KISS, set the TX delay in the TNC or soundmodem itself.

### 4.3 Several ports

To work several frequencies or links at once, drop `[transport]` and write one `[[port]]` block per port (double square brackets). The ports are numbered 0, 1, 2 ... in the order you write them.

```toml
mycall = "N0CALL-1"

[[port]]                     # port 0: 2 m soft modem
type = "tcp"
host = "127.0.0.1"
port = 8001
digipeat = true              # repeat other stations' frames on this port

[[port]]                     # port 1: 70 cm TNC
type   = "serial"
serial = "/dev/ttyUSB0"
speed  = 9600

[[port]]                     # port 2: internet link
type  = "axudp"
port  = 10093
peers = ["partner.example.net:10093"]
```

There is no fixed limit on the number of ports. Inside a `[[port]]` block you use the same keys as in `[transport]` (`type`, `host`, `port`, `serial`, `speed`, `crc`, `peers`, `channel`, `txd`, `baud`). A port with an unknown `type` or `crc` is left out, with a warning in the log.

**A TNC with two radios: one port per radio.** Give each radio its own `[[port]]`, with the same `serial` (or the same `host` and `port`) and its own `channel`:

```toml
[[port]]                     # first radio of the TNC
type    = "serial"
serial  = "/dev/ttyUSB0"
channel = 0

[[port]]                     # second radio of the same TNC
type    = "serial"
serial  = "/dev/ttyUSB0"
channel = 1
```

FluxNet opens the device once. A port without `channel` uses the first radio (0) only. Both entries need the same `type`, `speed` and `crc`; with `crc = "rmnc"` only channel 0 works. This works for KISS and 6PACK and has not been tried on a real TNC with two radios. Details: user manual, section 5.2.1.

### 4.4 Timing (normally leave alone)

The defaults suit most links. On a slow or crowded channel you can raise them:

```toml
[timing]
t1     = 3000      # milliseconds to wait for an acknowledgement before asking again (default 3000)
t1_max = 30000     # upper limit for that wait (default 30000)
t3     = 180000    # idle check on a quiet link, ms (default 180000 = 3 minutes)
n2     = 4         # how many tries before a link is declared dead (default 4)
```

With these defaults a silent station is given at least 45 seconds, and a neighbour node 80 seconds, however fast the link is.

### 4.5 AATiS AS296 USB modem

- **Linux:** the modem shows up as a `/dev/hidraw*` device that only root may open. As root, create `/etc/udev/rules.d/60-aatis-as296.rules` with these two lines:

```
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="7355", ATTRS{idProduct}=="0296", MODE="0660", GROUP="plugdev", TAG+="uaccess"
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="7355", ATTRS{idProduct}=="0607", MODE="0660", GROUP="plugdev", TAG+="uaccess"
```

  Then run `sudo udevadm control --reload-rules && sudo udevadm trigger` and unplug and replug the modem. If you are logged in on the desktop this is enough. For a service account, put it in the `plugdev` group (the group name differs between distributions).
- **macOS:** nothing to set up.
- **Windows:** do not run the original FlexNet with its AS296 driver at the same time as a FluxNet AS296 port. Both would use the modem and corrupt each other's traffic. Stop FlexNet first. Adding `refuse_on_flexnet = true` to the port makes FluxNet refuse to open the modem while an original FlexNet kernel is running.

---

## 5. The web console

As soon as FluxNet runs, open **<http://localhost:8080>** in a browser on the same PC. (On Windows, double-click the tray icon, or use the Start Menu entry "FluxNet Console".)

By default the console is reachable from this computer only. To use another port number, set the environment variable `FLUX_WEB_PORT` before starting FluxNet.

What you see:

- **Channels**: a table of your ports with name, transport, mode, status and peer (status "down" means the connection or serial line to the TNC is not open). For an AS296 modem it also shows the modem state.
- **Links / QSOs**: the AX.25 links that are up, being set up or being closed, including those to neighbour nodes, with the time since when (UTC).
- **Monitor**: the frames FluxNet hears and sends, with a link **full trace** to a page (`/trace`) with all of them. Times are UTC.
- **Node**: your node's callsign and the number of neighbours and routes, if you run one.
- **IP page** (`/ip`): the IP gateway, its routes and counters, if you use IP over AX.25. You can add, change and delete routes there while the station runs.

---

## 6. Using FluxNet

### 6.1 The built-in terminal

The manual of this release describes a console terminal for chatting and beaconing, but it is started from the source tree with developer tools, and the downloadable bundles do not document it. This guide therefore does not cover it. To connect to other stations, use a terminal program through host mode ([section 6.3](#63-tnt-and-other-terminal-programs-host-mode)) or a FlexNet program ([section 6.2](#62-windows-flexnet-programs-such-as-paxon)), or run a node ([section 7.1](#71-digipeater-and-node)) that others can connect to.

### 6.2 Windows FlexNet programs such as Paxon

FluxNet can stand in for the FlexNet kernel, so unmodified 32-bit FlexNet programs (Paxon, flextalk, ...) work against it. Without this, such a program reports "Kernel nicht geladen" (kernel not loaded).

**With the installer:** tick **Support FlexNet apps (Paxon, flextalk, ...)** on the Components page. The installer then:

- adds a `[flexapi]` section to `station.toml` (an existing `[flexapi]` section is left alone),
- points the registry value `HKLM\Software\FlexNet\Home` at the FluxNet folder, so that FlexNet programs load FluxNet's own `flxapi32.dll`. The old value is saved and put back when you uninstall.

FluxNet does not ship any original FlexNet programs. Paxon and the others stay where they are, and you start them as before.

**Service or desktop? The "profile" in plain words.** The `[flexapi]` section has a `profile` line that says where FlexNet programs can find FluxNet:

| `profile` | Use it when | Meaning |
|---|---|---|
| `"nt"` | FluxNet runs as the **Windows service** | Visible to all Windows sessions. This is the normal setting, and the service needs it. |
| `"legacy"` | FluxNet runs from the **tray launcher** on your desktop | Visible only to programs in your own session. This is what you get when you leave out the line. |

The installer chooses for you: service ticked gives `nt`, otherwise `legacy`.

> **Pitfall when you go back from the service to the tray launcher.** Unticking the service later does **not** switch the profile back. Windows refuses `nt` to a tray station started without administrator rights ("access denied"). The station then starts and runs, ports and node included, but **without** support for FlexNet programs: Paxon says "Kernel nicht geladen", and the tray launcher shows a warning. Run the service, start FluxNet as administrator, or change the profile. If you stop using the service, edit `station.toml` yourself:
>
> ```toml
> [flexapi]
> executable = 'C:\Program Files\FluxNet\flux_flexapi.exe'
> profile = "legacy"
> ```
>
> Going back to the service: set `profile = "nt"` again, or tick "Run as a Windows service" in the installer.

**Original FlexNet must not run at the same time.** With the `nt` profile, FluxNet takes the place of the FlexNet kernel, so a still-installed original FlexNet kernel service must be stopped and disabled.

**Programs that bring their own `flxapi32.dll`.** Paxon loads the DLL named in the registry value above. Some programs (flextalk is one) load the `FLXAPI32.dll` that sits in their own folder first, and so keep talking to the old kernel. If the program says the kernel is not loaded although everything else is right, close it, rename its old `FLXAPI32.dll` to `FLXAPI32.dll.orig`, and copy FluxNet's `flxapi32.dll` (from `C:\Program Files\FluxNet`) into the program's folder. To go back, delete the copy and rename the `.orig` file back. Repeat the copy after a FluxNet upgrade.

**Old FlexNet settings in the "VirtualStore".** If your old FlexNet was configured without administrator rights, Windows may have saved its settings in your user's private "VirtualStore", and there a leftover `Home` value wins over the real one, so FlexNet programs started without administrator rights load the old DLL. The installer fixes this for the user who runs it. Any other user runs this once in a normal (not elevated) command prompt:

```bat
reg delete "HKCU\Software\Classes\VirtualStore\MACHINE\SOFTWARE\WOW6432Node\FlexNet" /v Home /f
```

**Without the installer (ZIP)**, put the lines above into `station.toml` yourself (set `executable` to the full path of `flux_flexapi.exe` in your folder) and set the registry value from an administrator command prompt. First note the old value:

```bat
reg query "HKLM\SOFTWARE\FlexNet" /v Home /reg:32
reg add "HKLM\SOFTWARE\FlexNet" /v Home /t REG_SZ /d "C:\fluxnet" /f /reg:32
```

(`C:\fluxnet` stands for the folder that contains `flxapi32.dll`. `/reg:32` is needed because 32-bit programs read the 32-bit view of the registry.)

**Silent installation** with the FlexNet part: `FluxNet-Setup-x64.exe /S /FLEXAPPS`. (`/NOFLEXAPPS` switches the FlexNet part off even if FlexNet is detected.)

### 6.3 TNT and other terminal programs (host mode)

Terminal programs written for a TNC with the "WA8DED host mode" (such as **TNT**) can use FluxNet as if it were a TNC. You add a `[[hostmode]]` block to `station.toml`:

```toml
[[hostmode]]
port     = 0                  # which FluxNet port it serves (the number of the port)
tcp      = 8100               # listen on 127.0.0.1, TCP port 8100
pty      = "~/.fluxnet/tnc0"  # Linux/macOS only: a virtual serial device at this path
channels = 10                # number of host channels; must match TNT's tnc_channels
mycall   = "N0CALL-2"        # call used by the program; default: your mycall
```

You need `tcp`, `pty` or both. Details:

- **Channels:** channels 1 to `channels` are packet links; channel 0 carries beacons (unproto), the monitor and status texts. `channels` can be 1 to 254, default 10, and must be the same number as in your program (in TNT: `tnc_channels`, default 10).
- **A program that stops reading:** when data is no longer fetched, FluxNet asks the other station to wait and goes on later. Nothing is lost.
- **One program at a time.** A second connection is closed at once. Every new connection starts a fresh session, as a TNC does after power-on; when the program disconnects, its links are released.
- **Own SSID:** if you also run a node or the FlexNet programs interface, give host mode its own SSID (as in `N0CALL-2` above); otherwise they compete for the same connects.
- **TCP or pty?** TCP works on every system. A pty (a pseudo serial port) is available on Linux and macOS only; Windows has none, so use TCP there.

**TNT settings** (tested with TNT 1.9.2), in TNT's configuration:

| Connection | TNT lines |
|---|---|
| over TCP | `soft_tnc 2` and `device 127.0.0.1:8100` |
| over the pty (Linux/macOS) | `soft_tnc 0` and `device /home/you/.fluxnet/tnc0` (the path of the `pty` link) |

In both cases also set `tnc_channels` to the same value as `channels`.

Programs that need a real COM port on Windows, or DOS programs, could be reached through a virtual serial pair or DOSBox, but this is untested. Most TNC parameters of the host mode (`T`, `P`, `W` ...) are accepted but have no effect; `F` (frame wait, 10 ms units) and `N` (retries) do change the timers of the links.

---

## 7. Optional features

### 7.1 Digipeater and node

**Digipeater.** A *digipeater* repeats other stations' frames to extend their range. For a single-port station:

```toml
mycall   = "DB0XYZ-1"
digipeat = true
```

With several ports, write `digipeat = true` inside the `[[port]]` blocks that should repeat.

A frame can cross ports only when **both have `digipeat = true`**, including connects via
the node call. Without node port SSIDs, the next station must be directly reachable on the other port (heard there
or a static route without `via`) and must not have been heard directly on the receiving port.
Otherwise an enabled digipeater repeats on the receiving port only. With node port SSIDs,
see the node routing rules below.

Enabling both AXUDP and radio ports can put AXUDP traffic on air. Even with digipeating
off, a logged-in node user can open an onward connection with `CONNECT`.

**Node.** A *node* lets other stations connect to your station and be routed onward. Add a `[node]` section:

```toml
[node]
call     = "DB0XYZ"          # base callsign (default: the call part of mycall)
ssid_lo  = 0                 # it answers SSIDs from ssid_lo ...
ssid_hi  = 15                # ... to ssid_hi (default 0 to 15)
neighbors = ["DB0REL-1"]     # neighbouring nodes to exchange routes with
```

The node listens on every port. `CONNECT` opens a new link towards the target using the user's callsign and a path via the node. It looks up static routes, learned routes and directly heard stations. Use `C <call> via <digipeater>` to specify further digipeaters. With several ports, put `neighbors` in the `[[port]]` block for that neighbour.

For the port-SSID routing profile assign `node_ssid` to at least one `[[port]]`, for example `node_ssid = 0` on port 0 and `node_ssid = 1` on port 1. Each value must be within the node's served SSID range. Frames via the node call follow its routing, numeric hop, heard-station and SSID rules. A through connect joins two independent AX.25 links. Both ports still require `digipeat = true` to forward frames via the node call. Without assigned port SSIDs the established forwarding rules above apply.

Users get `CONNECT`, `FIND`, `NODES`, `USERS`, `MHEARD`, `INFO`, `HELP` and `BYE` with short forms. With port SSIDs bare `C` enters a conversation channel. The port-SSID profile negotiates uncompressed neighbour routing links; an original 2002 node has accepted an advertised route, carried a connection through FluxNet and processed its withdrawal over AXUDP. FIND can deliver returning DM results with configured search paths. Without port SSIDs remote FIND results cannot be reported. For full configuration see the user manual §7. The node still needs radio-channel and wider interoperability tests.

Leave out `[node]` for a plain station.

**(X)Net neighbours** are entered in `neighbors` like any other and need `node_ssid`. This is **not confirmed with a real (X)Net**, and FluxNet does not answer path queries, so (X)Net users see no path to or through your node.

**Mixed neighbours.** If one of two neighbouring FluxNet nodes has `node_ssid` and the other has none, their link stays up but no routes are exchanged. Use it on both or on neither.

**Fixed routes.** If FluxNet has not heard a station, or you want it reached in a certain way, add a route. `port` is the number of the `[[port]]` block (the first is 0). Without an SSID, `dest` covers all SSIDs.

```toml
[[route]]
dest = "DL1XYZ"
port = 2
# via = ["DB0ABC"]           # optional digipeaters
```

### 7.2 IP over AX.25

This carries ordinary TCP/IP traffic (IPv4) over packet radio; your computer sees a normal network card. **You need it only** if you want to run internet-style traffic (for example with amateur-radio network addresses in 44.x.x.x) over your radio ports. If you just chat, connect and digipeat, skip this.

Forwarding of other stations' IP traffic is **off** by default.

**Basic configuration**

```toml
[ip]
address = "44.130.63.47"       # your computer's address on this network (example!)
call    = "N0CALL-10"          # callsign for IP traffic; give it an SSID of its own
port    = 0                    # default radio port
# mtu = 576                    # default 576; must match the network card's setting

[[ip.route]]
dest  = "44.130.20.78"         # an address, a prefix like "44.130.20.0/24", or "default"
via   = "DB0BM-8"              # the station that reaches it
mode  = "ui"                   # "ui" = single datagrams, "vc" = TCP over a connected link
```

Add more `[[ip.route]]` blocks as needed (optionally `digis = ["DB0TTM"]` for a path). A route you write here is permanent: automatically learned routes never replace it. Routes can also be changed on the web console's IP page while the station runs.

**One-time setup by system**

- **Linux** (as root, once; use the account that runs FluxNet, `fluxnet` here):

```sh
ip tuntap add dev fluxnet0 mode tun user fluxnet
ip addr add 44.130.63.47/32 dev fluxnet0
ip link set fluxnet0 mtu 576 up
ip route add 44.130.0.0/16 dev fluxnet0
sysctl -w net.ipv6.conf.fluxnet0.disable_ipv6=1
```

  The device is called `fluxnet0` by default (`tun = "fluxnet0"` in `[ip]`). Route only the address ranges you really reach by radio. **Never route all of 44.0.0.0/8** there: the block 44.192.0.0/10 is ordinary internet space today. To keep the device after a reboot, use your distribution's network configuration.

- **macOS** (as root, once; run inside the bundle folder):

```sh
sudo chown root:staff flux_tun_helper && sudo chmod 4750 flux_tun_helper
sudo mkdir -p /etc/fluxnet
sudo tee /etc/fluxnet/tun.conf >/dev/null <<'CONF'
address = 44.130.63.47
mtu     = 576
route   = 44.130.0.0/16
CONF
```

  Replace `staff` by the group of your user. The same rule applies: never route all of 44.0.0.0/8. On macOS the `tun` key is not used.

- **Windows:** IP over AX.25 works only when FluxNet runs as the **service** (it needs to create a network adapter). The installer includes the adapter driver library `wintun.dll`. Add to `[ip]`:

```toml
[ip]
address     = "44.130.63.47"
tun         = "FluxNet"                # name of the adapter
host_routes = ["44.130.0.0/16"]        # what goes over the radio
```

Further settings (connected mode, forwarding, header compression, "FlexNet-identical" behaviour) exist; they are described in the user manual (`docs/user-manual.md`, section 5.7), and `flexnet_identical` has a warning there: read it before using it.

### 7.3 DAMA and port mode letters

**DAMA** is a polling scheme: one station (the *master*) asks its connected stations one by one when they may transmit, so they do not interfere. You normally need nothing for the *slave* side. **A port that is polled by a DAMA master becomes a slave on its own** and then transmits only when polled.

Port mode letters are written per port as `port_mode`:

```toml
[[port]]
type      = "serial"
serial    = "/dev/ttyUSB0"
port_mode = "su"
```

The letters that do something in FluxNet:

| Letter | Effect |
|---|---|
| `m` | This port is a **DAMA master**: it polls its connected stations in turn. |
| `u` | **Refuse a DAMA master**: a station that polls us as master is told "DAMA master not allowed" and disconnected. |
| `s` | **Shared transmitter**: ports with `s` take turns, only one transmits at a time (for ports with channel access: KISS serial, 6PACK, AS296). |
| `d` | Full duplex (no carrier sense). `duplex = true` does the same. |
| `c` | KISS with the RMNC checksum. `crc = "rmnc"` does the same. |
| `x` | **TX off**: nothing goes on the air, receiving continues. |
| `-` | **Port off.** |
| `a` | On a node with port SSIDs, announce and discover routing neighbours. This can automatically transmit frames and open connections. |
| `y` | On a node with port SSIDs, permit direct input on a port with no assigned node SSID. |

Other letters (`p`, `t`, `r`, `z`) are stored and shown but do nothing, and FluxNet warns about them. Unknown letters are ignored with a warning. DAMA has been checked over the internet (AXUDP) link and in simulation, not on a radio channel (see [section 10](#10-known-limitations-of-this-release-candidate)).

---

## 8. Updating and uninstalling

### Coming from rc.4: check these

- **6PACK TX delay:** without `txd` it is now 250 ms at every bit rate. A `txd` you set (or that the FlexNet import wrote) is still used; below 25, others may not decode you.
- **Windows service:** update with "Run as a Windows service" ticked. It then starts some minutes after boot. A service you registered by hand (ZIP) needs step 4 of `service\README.md`.
- **Windows tray station under `C:\Program Files`:** its data is now in `%LOCALAPPDATA%\FluxNet\data`.
- **`last-error.txt`:** look whether the station has written a warning (see [section 9](#9-troubleshooting)).
- **Linux service:** copy the new `service/fluxnet.service` again (see below).
- **FlexNet programs:** station and `flux_flexapi` from the same release, as below.

### Coming from rc.2 or rc.3: check these too

- `channel` on a KISS port now counts. A port without it hears the first radio (0) only.
- Two `[[port]]`s on one device or one TCP connection need different channels, else the second is left out.
- `baud` under `[transport]` now counts (6PACK).
- A 6PACK port without `txd` now has a longer TX delay and waits longer before sending. If you copied `txd = 0` from an old example, remove it.
- A port with an unknown `type` or `crc` is left out, with a warning in the log. `crc` in capitals (`"SMACK"`) now takes effect.
- Callsigns are now checked. A mistyped `mycall`, `[node] call` or `[ip] call` stops the start, with a message naming the key. A bad callsign in a route, neighbour, `path` or host mode entry skips that entry, with a warning in the log.
- **macOS and Linux:** use the new helper programs (`flux_rawfd`, `flux_tun_helper`) and repeat their root step, also for copies you keep elsewhere. An old macOS helper can leave an AXIP port deaf.
- **FlexNet programs:** the station and `flux_flexapi` must come from the same release. The installer takes care of this. With the ZIP, check `executable` under `[flexapi]` and the registry value `Home`: both must point to the new folder.

### Windows

- **Update:** run the new `FluxNet-Setup-x64.exe` over the old installation. The installer stops the running FluxNet (and the service) first, replaces the program files and **keeps your `station.toml` and the `data` folder**. An existing service is registered again with the new version. An existing `[flexapi]` section stays; with the service ticked, its profile is set to `nt`.
- **Uninstall:** use **Apps > Installed apps** (or Add/Remove Programs), or the Start Menu entry "Uninstall FluxNet". The uninstaller stops FluxNet and removes the service. It **keeps** `station.toml` and `data`; delete the install folder by hand if you do not need them. The `HKLM\Software\FlexNet\Home` value is put back as it was.
- **ZIP:** stop FluxNet, unpack the new ZIP into a new folder and copy `station.toml` (and `data`) over. To uninstall, stop it and delete the folder (and remove a service you registered).

### Linux and macOS

- **Update:** stop FluxNet (`./stop`, or stop the service). Unpack the new bundle in a new folder and copy your `station.toml` and `data` folder from the old one. If you run it as a service from `/opt/fluxnet`, move the old folder away and put the new one there instead (the Linux service keeps its data in `/var/lib/fluxnet`, which stays). The new folder has new helper files, so repeat the one-time root steps you use (for example `setcap` for AXIP, the setuid step on macOS). On Linux, if you run the service, also copy the new `service/fluxnet.service` to `/etc/systemd/system/` again (or add `KillMode=mixed` to yours, then `sudo systemctl daemon-reload`): without that line systemd stops the helper programs together with the station.
- **Uninstall:** stop and remove the service (Linux: `sudo systemctl disable --now fluxnet`, then delete `/etc/systemd/system/fluxnet.service`; macOS: `launchctl unload ~/Library/LaunchAgents/de.eligs.fluxnet.plist`, then delete that file). Then delete the bundle folder, and any root-level leftovers you created (the TUN device, `/etc/fluxnet/tun.conf`, the udev rule).

---

## 9. Troubleshooting

**The station does not start.** The reason is written to `last-error.txt` next to `station.toml`; if FluxNet may not write there (the tray launcher with FluxNet under `C:\Program Files`), to `%LOCALAPPDATA%\FluxNet\last-error.txt`. The Windows tray launcher shows the text in a message box, and the Windows service also puts it in the Application event log (source `FluxNet`). Most often `station.toml` has a mistake: check quotes around text (`"..."`), lists written as `["DB0REL-1"]`, section headers like `[transport]`, and your callsigns. The next successful start removes the file.

**The station runs, with a warning.** Some parts of FluxNet are extras: support for FlexNet programs (`[flexapi]`), IP over AX.25 (`[ip]`), host mode (`[[hostmode]]`), the web console, and the helper program of an AS296 modem (that port is down meanwhile). If one of them fails, at start or later, the ports and the node keep running. FluxNet tries it again, after 5 seconds at first and at most every 5 minutes in the end, and says once what is missing, why, and what you can do: in the log and in `last-error.txt` (same places as above), headed "FluxNet is running, with a warning." The Windows tray launcher shows it in a warning box, and the service puts a warning in the Application event log. When the failed part has run for 10 minutes again, FluxNet removes its warning from `last-error.txt` and says so once in the log; a file with no warning left is deleted. A `[flexapi]` `executable` that does not exist is different: it is only looked for again at the next start.

**A setting seems to be ignored.** Most misspelled keys are ignored without a message. Compare with the examples here. Also remember to restart FluxNet after editing.

**A port is missing, or a second radio is not heard.** Read the log. A port that cannot be used is left out with a warning. `ignoring frames on channel 1, which no port uses` means that radio has no `[[port]]` of its own (see [section 4.3](#43-several-ports)).

**"Connection refused" with KISS over TCP.** Direwolf (or your soft modem) is not running or not listening on that port. Check the `KISSPORT` line in Direwolf's config (default 8001), and that `host` and `port` in `[transport]` match. FluxNet reconnects automatically when the soft modem comes back.

**No TNC found / the serial port will not open.** Check the exact device name (`/dev/ttyUSB0`, `/dev/ttyACM0`, `/dev/tty.usbserial-XXXX`, `COM3`), that the cable is plugged in, that no other program uses the port, and that `speed` matches your TNC. A missing or unplugged port does not stop the station: the port stays "down", FluxNet retries every 5 seconds and logs only when the state changes. A long name such as `/dev/serial/by-id/usb-...` is followed to the real device on every attempt (the serial driver cannot open names longer than 63 characters); if the name is still too long, use a shorter symlink.

**6PACK: the TNC receives but nothing is sent, or the log says "dropped undecodable frame(s)" with a checksum that is off by exactly 8 (0xF7).** The TNC has probably not been assigned an address. FluxNet sends the auto-config byte `0xE8` once a second and expects `0xE9` (one TNC) back. If the log warns about "no answer to the address assignment", check the cable, the TNC's power and that it runs 6PACK firmware. One tester has confirmed on a TNC2C that the assignment works.

**Linux: permission denied on the serial port.** Normal users usually may not open serial ports. On many distributions you must be in the `dialout` group: `sudo usermod -aG dialout <your user>`, then log out and in again (for a service, add the service account to the group). The group name can differ between distributions.

**Linux: AXIP does not come up.** The helper `flux_rawfd` needs its privilege (`sudo setcap cap_net_raw+ep flux_rawfd`). AXIP does not exist on Windows; use AXUDP there.

**A port number is already in use.** Something else already uses the TCP port of the web console (8080), your AXUDP `port`, or the TCP port of a `[[hostmode]]` entry. Pick a free port. A busy AXUDP port stops the start; a busy port of the web console or of host mode only gives a warning (see "The station runs, with a warning" above). For the web console use `FLUX_WEB_PORT`. Also check that you do not have two FluxNet instances running (for example tray launcher and service together).

**AXUDP: nothing arrives.** Check that the partner has your address and your port, that your firewall or router allows UDP to your `port`, and that the partner's address and port are in your `peers` list. Packets from addresses not listed in `peers` are dropped.

**Windows: SmartScreen warns about the installer.** The installer is not signed. Click **More info**, then **Run anyway**.

**Windows: Firewall.** The web console and FluxNet's internal connections stay on this computer. An AXUDP port listens on the network, so at the first start of a tray station Windows asks whether to allow **Erlang** (the runtime FluxNet uses): allow it if partners must be able to reach you. The service gets no such question; for it, allow incoming UDP on your `port` yourself if Windows blocks it. The uninstaller removes the rules for FluxNet's programs.

**Windows: Paxon says "Kernel nicht geladen".** Look for a warning in `last-error.txt` (see "The station runs, with a warning" above). Check that "Support FlexNet apps" was installed, that the profile matches how FluxNet runs (service: `nt`, tray: `legacy`, see [section 6.2](#62-windows-flexnet-programs-such-as-paxon)), that FluxNet is actually running, and that the original FlexNet kernel is stopped.

**macOS: "cannot be opened because it is from an unidentified developer" or the program is killed.** Gatekeeper blocks the download. Run `xattr -dr com.apple.quarantine <bundle folder>` once on the unpacked folder.

**macOS / Linux: IP over AX.25 does not start.** Check that the one-time root steps of [section 7.2](#72-ip-over-ax25) are done, and that the TUN device or helper belongs to the right user.

**Where are the logs?**

- Started with `./start` or `start.bat`: in the terminal window.
- Linux service: `journalctl -u fluxnet` (the standard systemd log).
- macOS launchd with the template: `/opt/fluxnet/fluxnet.log` and `/opt/fluxnet/fluxnet.err`.
- Windows service and tray launcher: no running log is kept. Why a start failed, or what a running station does without, is in `last-error.txt` (see "The station does not start" above); the System event log's "distribution name conflict?" says only that the service stopped at once. If the station crashes as a service, a crash file (`erl_crash.dump`) is written into the `data` folder.
- The web console shows live traffic on its Monitor and `/trace` pages.

---

## 10. Known limitations of this release candidate

This is a release candidate. Please tell us what works and what does not.

- **Little testing on radio hardware.** 6PACK is confirmed on one TNC2C (receive, transmit, digipeating), the AS296 modem by one report (receive, transmit, digipeating at 9600 bit/s). No KISS TNC is confirmed, and no connect over radio.
- **(X)Net neighbours** are not confirmed with a real (X)Net; path queries between nodes are not answered.
- **The Windows fixes of this release** were tried in virtual machines with test builds, not yet with the released installer or on a real PC.
- **Several radios on one TNC** have not been tried on a real TNC.
- **Two nodes calling each other over the internet:** if a packet overtakes its own repeat just then, the link can stay down for about 3 minutes.
- **Node users:** when an onward `CONNECT` fails or the other station disconnects, lines still waiting in the user's TNC can arrive afterwards and are read as node commands.
- **Links between nodes** were compared with FlexNet over local AXUDP, not on radio.
- **DAMA** has been checked over the internet (AXUDP) and in simulation, not on a radio channel.
- **The binaries are not signed.** Windows SmartScreen shows "unknown publisher" and macOS Gatekeeper blocks the download until you clear the quarantine flag (see sections 3.1 and 3.4).
- **Older Linux distributions** may not run the bundles (built on Ubuntu 24.04).
- **No bundle for Intel Macs**, and no `.deb` or `.pkg` package yet.
- **AXIP (raw IP) works on Linux and macOS only**, not on Windows.
- **IPv6 is not carried** over AX.25.
- The port-SSID profile matches measured CONNECT, FIND and selected CONVERS outputs; the identification banner and other commands differ. Compressed routing links, exact retry timing and administrative commands remain incomplete.

All known problems are listed in [known-issues.md](known-issues.md). For more detail see `docs/user-manual.md` (the full manual) and `docs/compatibility.md` (what is compatible with FlexNet and at what level).

73 and good packet!
