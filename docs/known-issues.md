# Known issues and limitations

What a station operator should know before relying on FluxNet. The list is for
release 26-12-01-rc.3; fixes made after it are marked. The levels of
compatibility with FlexNet are in [compatibility.md](compatibility.md).

## TNCs and radio hardware

### No KISS or 6PACK TNC has been confirmed on real hardware

- **What happens:** unknown. The drivers have not been confirmed with a physical serial
  KISS or 6PACK TNC. KISS over TCP has been checked with Direwolf, and one field report
  covers an AATiS AS296 modem (receive, transmit, digipeating at 9600 bit/s).
- **Affected:** everyone with a hardware TNC. An AS607 modem is untested too.
- **Workaround:** test on a quiet channel first, watch the log, and report what you see.
- A first 6PACK test on a real TNC failed because the TNC had no address. FluxNet now
  assigns one; this has not been confirmed on a TNC. A warning that the TNC has not
  answered, or a count of bad checksums, points to this.

### A second radio channel of a 6PACK TNC is mixed into the port (fixed after rc.3)

- **What happens:** frames heard on the TNC's other radio are taken as heard on this
  port. A connect from there is answered on the port's own radio.
- **Affected:** 6PACK TNCs with more than one radio channel, or several TNCs on one
  line, in rc.3. A TNC with one radio channel is not affected.
- **Workaround:** in rc.3, leave the second radio disconnected. The fix is in the source
  but not in a release yet.

### A second radio channel of a KISS TNC or soundmodem is mixed into the port (open)

- **What happens:** FluxNet accepts frames from every KISS channel as its own and always
  transmits on the first channel. A connect heard on the second radio is answered on the
  first.
- **Affected:** KISS TNCs and soundmodems with more than one radio channel, serial or
  TCP. One radio channel is not affected.
- **Workaround:** offer FluxNet only one radio channel per TNC or soundmodem.

### Two ports cannot share one TNC line

- **What happens:** each `[[port]]` opens its serial line by itself, so one port cannot
  use one radio of a two-radio TNC while a second port uses the other.
- **Affected:** owners of TNCs with two radios.
- **Workaround:** none for the second radio. Use one TNC line per port.

### TX delay

- **What happens:** the 6PACK TX delay (`txd`) is 0 unless you set it. What that does on
  air has not been tested. To KISS TNCs FluxNet sends no TXDELAY, persistence or slot
  time at all.
- **Affected:** 6PACK and KISS ports.
- **Workaround:** 6PACK: set `txd` (units of 10 ms) to what your radio needs. KISS: set
  the values in the TNC or soundmodem itself.

### No carrier sense on KISS ports

- **What happens:** KISS tells FluxNet nothing about a busy channel. A KISS serial port
  only waits after its own transmissions; KISS over TCP does not wait at all.
- **Affected:** KISS ports on shared radio channels.
- **Workaround:** make sure the TNC or soundmodem does carrier sense.

### Smaller points

- 6PACK: the TNC's LEDs, calibration and watchdog are not supported.
- AS296: do not run FlexNet's AS296 driver and FluxNet on the same modem at the same
  time.

## Node, digipeater and routing

- **Not tried on radio.** The node's routing was measured against a FlexNet node over
  AXUDP only. Choosing a port when digipeating without node port SSIDs is provisional:
  FlexNet's rule is not confirmed. _Workaround:_ watch what goes on air when you enable
  repeating.
- **Internet frames can go on air.** With `digipeat = true` on an AXUDP port and on a
  radio port, AXUDP peers can make your radio transmit. A logged-in node user's
  `CONNECT` can use the radio even without digipeating. _Workaround:_ enable repeating
  and peers only where you want this.
- **No compressed routing links**, and retry timing differs from FlexNet's (FluxNet
  holds and calls a neighbour about as long, but waits 3 minutes between calls). Behaviour on
  a congested channel is incomplete. _Affected:_ links to other nodes. _Workaround:_ none.
- **Missing commands:** administrative commands and parts of the FlexNet command shell,
  a separate TALK function, sysop privileges. _Affected:_ node users and sysops.
  _Workaround:_ use the configuration file for administration.
- **FIND** without node port SSIDs reports only what your own node knows. With port
  SSIDs a `found via` answer is a hint: it may not belong to your request.
- **Conversation channels** need node port SSIDs. The `idle_minutes` limit applies to
  every session, with no exemption.
- **FlexNet route files (`.FPR`) cannot be imported.** Enter static routes as
  `[[route]]`.
- **Repeated twice:** a transmission heard on two ports that both repeat can be sent
  twice. _Workaround:_ repeat on only one of two ports that hear the same stations.
- **Neighbour under another SSID:** without node port SSIDs, a neighbour node is only
  recognised when it connects from the call in `neighbors` to your node call, SSID
  included. Otherwise it is treated as a user and gets the node prompt. _Workaround:_
  enter each other's exact node call.
- **Restarts:** without node port SSIDs the list of heard stations is lost, and each
  station has to be heard again. With port SSIDs it is saved only on an orderly stop.

## DAMA and port modes

- DAMA master and slave were checked over AXUDP only, not on radio. A DAMA slave
  disconnects without sending DISC.
- The port mode letters `p`, `t`, `r` and `z` are stored but have no effect.

## Links and IP

- AX.25 links use modulo 8 only.
- Raw AXIP does not work on Windows. _Workaround:_ use AXUDP, which is what FlexNet/32
  on Windows uses. IPv4 only. AXIP peer names are looked up at start only; restart after
  an address change.
- IP over AX.25: on Windows only in the Windows service. IPv6 is not carried. Forwarding
  is off unless you turn it on. Not compared with FlexNet on air. FlexNet's IP route file
  cannot be imported yet.

## Programs, configuration and packaging

- **FlexNet applications (Windows):** not every API call behaves like the original
  ([compatibility.md](compatibility.md)). Some programs keep loading their own old
  `flxapi32.dll` ([install guide](install-guide.en.md)). After leaving service mode, set
  the profile to `legacy` yourself (manual §6.4).
- **Host mode:** most TNC parameters are stored but change nothing. Windows has no
  pseudo-terminals; use TCP.
- **Configuration:** unknown keys are ignored without a warning, so check spelling.
  `data_dir` has no effect; set `FLUXNET_DATA` instead.
- **Packaging:** no Intel Mac package, `.deb` or `.pkg`. The binaries are unsigned. The
  Linux bundles are built on Ubuntu 24.04 and may not run on older systems. Windows 10
  version 1511 or newer is required.

## Developer notes

### `FluxChannel.RawFd` leaks one file descriptor per `open/1`

- **What:** the fd received from `flux_rawfd` via `SCM_RIGHTS` is never closed.
  Every `RawFd.open/1` (each AXIP socket acquisition, e.g. per channel start or
  restart) leaves one fd open in the BEAM for the life of the VM.
- **Affected:** AXIP ports only. Small, bounded by the number of socket acquisitions.
  **Workaround:** restart the station if it matters.
- **Cause (proven from OTP source, `erts/emulator/nifs/unix/unix_socket_syncio.c`
  `essio_open_with_fd` and `prim_socket_nif.c` close):** `RawFd.wrap/2` calls
  `:socket.open(fd, …)`, which defaults to `dup: true`. OTP then `dup()`s the fd
  and closes only the duplicate on `:socket.close` (`closeOnClose`). The
  original fd stays open. With `dup: false` OTP never closes the fd at all.
- **Why not fixed:** OTP offers no call to `close()` a raw integer fd. A fix needs
  a tiny NIF (e.g. in `flux_native`, Unix-only) or a protocol change in which the
  helper and core agree on ownership differently.

### Fixed: an AXIP port on macOS could come up deaf (the "RawFdTest flake")

- **What:** the socket received from `flux_rawfd` was the right one, but its receive
  side was shut down: every `recvfrom` returned 0 bytes with no address, at once and
  for good. An AXIP port in that state hears nothing and keeps a CPU core partly busy
  until it is restarted. No foreign descriptor is read or closed.
- **Cause (measured on macOS 15, Darwin 24.6):** the helper exited right after sending. If
  the core had not received the fd yet, its only reference was the one in flight, and
  the closing of any Unix socket (the helper's own is enough) let the kernel treat it
  as garbage. 200 handoffs each: 114 and 145 failures with the old helper, none when
  the helper holds the fd until receipt. On Linux 7.0, 1000 handoffs with the old
  helper had no failure.
- **Fix:** the helper keeps the fd until the core closes the connection. The fix is in
  the helper, so an installed `flux_rawfd` has to be replaced (and made setuid again).
- **Not measured:** the raw socket itself (needs root); the tests use a UDP socket.
