# flux_as296 — the AATiS AS296 USB modem sidecar

`flux_as296` connects FluxNet to an **AATiS AS296** USB packet modem (9k6/4k8 FSK, 1k2 AFSK,
POCSAG receive), and, untested, to the **AS607**. The FluxNet core (`FluxChannel.AS296`) spawns it
as an Erlang Port and talks to it over stdin/stdout. It exits when stdin closes.

It is a **clean-room** implementation from the analysis repo's documentation:
`doc/channel-as296.md` (the Windows driver `as296.dll`, verified in disassembly),
`doc/hw-as296.md` (the kit's hardware docs), and the facts in `doc/driver-linux-as296.md` §6.2.
No code, structure or comments from the GPL Linux driver are used.

## What it does
- **Find** the modem by USB VID `0x7355` / PID `0x0296` (`0x0607` for an AS607), optionally by
  USB serial-number string or OS HID path. The first match wins, like `as296.dll`.
- **Configure** it on every open with the 9-byte HID feature report:
  `00, 0x10|mode, TxD9600, TxD1200, 02, 02, TxD4800, 02, C0`. The POCSAG modes send
  `00, 0x30|(mode-5), 0, 0, 0, 0, 0, 0, C0`. These are the same bytes as `as296.dll`.
- **TX:** the core sends a ready RMNC CRC-KISS frame. The sidecar cuts it into 8-byte output
  reports (report ID 0) and pads the last one with `C0`.
  - If the TX delay for the mode's TX rate has changed since the modem last got one, the
    sidecar first sends the KISS TXDELAY command `C0 01 <txd> C0` as its own report (as the DLL
    does).
- **RX:** it reads the 8-byte input reports. Status reports `C0 21 ?? VV SS ?? ?? C0` are taken
  out and sent as STATUS; all other bytes go to the core as the KISS stream.
- **"Not ready":** while the last status has bit `0x02` set (firmware 1.0g and later, per the
  Linux driver), a TX is refused with `busy`, and the core holds the frame.
- **Re-find and reopen** after any read/write error, a short report or an unplug, every 500 ms,
  and resend the configuration.
- **POCSAG modes** (5, 6) are receive-only, so TX is refused.

Channel access (when to transmit) is **not** done here. The core does it from the DCD/PTT bits,
as FlexNet's kernel does for `as296.dll` (`FluxChannel.ChannelAccess`).

## Backends (the `hidapi` crate, 2.6.7)
| OS | Backend | Build needs | Notes |
|---|---|---|---|
| Linux | `linux-native-basic-udev`: pure Rust, hidraw + sysfs | nothing beyond Rust | no libudev, no libusb, no kernel-driver detach; needs a udev rule for access (below) |
| Windows | `windows-native`: pure Rust over `HID.DLL` + SetupAPI | nothing beyond Rust | the in-box HID class driver; no WinUSB/Zadig |
| macOS | the HIDAPI C library's IOHIDManager backend (compiled by the crate with `cc`) | Xcode command-line tools | hidapi opens the device **exclusively** on macOS by default (`hid_darwin_set_open_exclusive(1)` in `hid_init`) |

Licences: [THIRD-PARTY-NOTICES.md](../../THIRD-PARTY-NOTICES.md). The C HIDAPI code (macOS
builds only) is used under its BSD-style licence.

### Linux: the udev rule
hidraw nodes belong to root by default. As root, create `/etc/udev/rules.d/60-aatis-as296.rules`
with:

```
# AATiS AS296 / AS607 USB packet modems (FluxNet flux_as296)
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="7355", ATTRS{idProduct}=="0296", MODE="0660", GROUP="plugdev", TAG+="uaccess"
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="7355", ATTRS{idProduct}=="0607", MODE="0660", GROUP="plugdev", TAG+="uaccess"
```

Then run `udevadm control --reload-rules && udevadm trigger` and re-plug the modem.
- `TAG+="uaccess"` gives the logged-in desktop user access.
- `GROUP="plugdev"` covers a service user in that group (Debian/Ubuntu; other distributions may
  use another group).
- _TODO: verify_ on a real AS296.

## Windows: never run it next to FlexNet's `as296.dll`
Both use the Windows HID class driver, and both open the device shared, so both can have it open
at once. The HID class driver gives each open handle its own copy of the input reports. The two
programs' output and feature reports then interleave on one modem, corrupting each other's KISS
stream and overriding each other's mode and TX delays. That this breaks both is _inferred_ from
those semantics, not tested.

Neither program can see the other's handle. As a cheap safeguard, the sidecar checks before each
open whether a FlexNet presence mutex exists:
- `FlexNet-Controller` (the 2000 FLEXCTL);
- `Global\FlexNet Kernel` (the 2002 `flexnet.dll`).

FluxNet's own `flux_flexapi` creates the same names, so the check only counts when the station
runs no FlexNet-API shim (the core passes that as `own_shim`).
- **Default:** log a warning once and open anyway. A running FlexNet need not use an AS296 at all
  (e.g. an AXIP-only FlexNet).
- **`refuse_on_flexnet = true`** (station.toml) refuses to open the modem while such a kernel runs,
  re-checking every 5 s.

## Port protocol
`packet: 4` framing (4-byte big-endian length); the first body byte is the tag; integers are
big-endian. Source of truth: `src/msg.rs`; the Elixir side is `FluxChannel.AS296.Protocol`.

| Tag | Direction | Body |
|---|---|---|
| `01` CONFIG | core → | `mode txd9600 txd4800 txd1200 vid:u16 pid:u16 flags sel_kind sel_len:u16 sel` (flags: bit 0 own_shim, bit 1 refuse_on_flexnet; sel_kind 0 first, 1 USB serial, 2 HID path). (Re)opens the device |
| `02` TX | core → | one RMNC CRC-KISS frame |
| `03` SET_TXD | core → | `txd9600 txd4800 txd1200` |
| `81` RX | → core | KISS stream bytes (status reports removed, `C0` fill kept) |
| `82` STATUS | → core | `version status raw[8]` |
| `83` DEVICE | → core | `state info`: 0 down, 1 up, 2 refused; info is UTF-8 text. Sent on change |
| `84` TX_DONE | → core | `result`: 0 ok, 1 busy (not ready), 2 error, 3 receive-only, 4 no device |
| `85` LOG | → core | `level text`: 0 info, 1 warning, 2 error |

## Testing without hardware
- `cargo test` covers:
  - config report bytes per mode, including POCSAG;
  - the TXDELAY report and its escaping;
  - chunking and padding, checked against the RMNC `kiss_frame` vectors in
    `test/vectors/kiss.json`;
  - status recognition;
  - the Port protocol;
  - the engine against a mock device: open/configure, TXDELAY only on change, status demux,
    busy, write/read errors, a short report, unplug/replug, and the FlexNet warn/refuse check.
- `FLUX_AS296_FAKE=loopback` replaces the modem with a fake that sends one status report
  (version `0xFE`) and returns every output report as an input report. The Elixir tests
  (`apps/flux_channel/test/as296_test.exs`) use it to run a full connected-mode QSO through the
  real binary. **It is not a model of the firmware.**

## Needs real hardware (_TODO: verify_)
- The report descriptor, `wMaxPacketSize`, `bInterval`, and so the USB throughput at 9600 Bd.
- How often status reports come, and the meaning of the status bits:
  - DCD `0x04` and PTT `0x08` are both drivers' reading;
  - not-ready `0x02` is the Linux driver's only;
  - the other status bytes are unknown.
- The config report's three `02` bytes: try `00`/`01`/`02`/`FF` (channel-as296.md §5.4).
- What the modem fills a partial input report with.
- POCSAG: what the firmware delivers in modes 5 and 6.
- Whether AS296 units have distinct USB serial strings (for `usb_serial`).
- The AS607 as a whole.
- The udev rule, and the macOS exclusive open with a real device.
