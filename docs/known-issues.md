# Known issues and limitations

What a station operator should know before relying on FluxNet. The list is for
release 26-12-01-rc.5. The levels of compatibility with FlexNet are in
[compatibility.md](compatibility.md).

## TNCs and radio hardware

### Little confirmed on real TNC hardware

- **Confirmed:** 6PACK with one TNC2C at 9600 bit/s on Linux (receive, transmit, digipeating,
  recovery after switching the TNC off and on and after pulling the USB cable), and the AATiS
  AS296 modem (receive, transmit, digipeating). Both rest on field reports. KISS over TCP has
  been checked with Direwolf, without a radio.
- **Not confirmed:** any KISS TNC, an AS607 modem, other 6PACK TNCs and firmware versions, and
  with 6PACK a connect over radio, long frames, a busy channel and long runs.
- **Workaround:** test on a quiet channel first, watch the log, and report what you see.
- With 6PACK, a warning that the TNC has not answered the address assignment, or a count of bad
  checksums, means it has no address.

### Several radios on one TNC

- Not confirmed on a real TNC or soundmodem with several radios.
- With the RMNC checksum only channel 0 works.
- The import of an old FlexNet configuration does not set `channel`. Add further radios by
  hand (user manual §5.2.1).

### TX delay

- **6PACK:** without `txd` the delay is 25 (250 ms) at every bit rate. This rests on one report
  from a radio at 9600 bit/s, where 10 was too short and 25 worked; how much a radio needs is not
  known. Set `txd` (units of 10 ms) if yours needs more, or less to save air time.
- **KISS:** FluxNet sends no TXDELAY, persistence or slot time. Set them in the TNC or
  soundmodem.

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

- **Not tried on radio.** The node was compared with a FlexNet node over AXUDP only. The
  neighbour links (restarts, cuts, calls that cross, routes) were compared again for this
  release; forwarding, `FIND` and conversation channels were not. Choosing a port when digipeating without node
  port SSIDs is provisional: FlexNet's rule is not confirmed. _Workaround:_ watch what goes
  on air when you enable repeating.
- **Internet frames can go on air.** With `digipeat = true` on an AXUDP port and on a
  radio port, AXUDP peers can make your radio transmit. A logged-in node user's
  `CONNECT` can use the radio even without digipeating. _Workaround:_ enable repeating
  and peers only where you want this.
- **(X)Net neighbours: not yet confirmed.** One report with rc.4 showed no route exchange,
  because FluxNet did not understand (X)Net's greeting. That is changed, from a description of
  how (X)Net behaves and tested against a scripted stand-in only. The same report saw no routes
  from its neighbour even once the greeting was accepted; why is not known. _Affected:_ links to
  (X)Net nodes. _Workaround:_ none; watch the log and `NODES`, and report what you see.
- **No path queries.** FluxNet ignores the path query and its answer on routing links, and says so
  once in the log. _Affected:_ users of a neighbouring node, for example (X)Net, who see no path
  to or through your node. _Workaround:_ none.
- **Neighbour without `node_ssid`:** next to a neighbour with `node_ssid`, the link stays up
  but no routes are exchanged. _Workaround:_ give both nodes `node_ssid`, or neither. Both
  say so once in their logs.
- **Neighbour under another SSID:** without node port SSIDs, a neighbour node is only
  recognised when it connects from the call in `neighbors` to your node call, SSID
  included. Otherwise it is treated as a user and gets the node prompt. _Workaround:_
  enter each other's exact node call.
- **No compressed routing links**, and retry timing differs from FlexNet's (FluxNet
  holds and calls a neighbour about as long, but waits 3 minutes between calls). Behaviour on
  a congested channel is incomplete. _Affected:_ links to other nodes. _Workaround:_ none.
- **Slow other side:** when one side of a connection through your node has left, FluxNet still
  delivers what it has taken. If the other side takes nothing for 60 seconds, the rest is
  dropped and that side is disconnected.
- **Typed for a station that has just left:** when the station a node user is connected to
  disconnects, lines the user typed for it that had not reached your node yet (the node had
  asked him to wait, or they were still on the way) arrive after the return to the node and
  are read as node commands. The same can happen when a `CONNECT` is refused or fails: lines
  typed during the attempt that were still in the user's TNC then arrive at the node prompt.
  AX.25 does not say when a line was typed. _Workaround:_ none; the node answers what is no
  command with an error.
- **Missing commands:** administrative commands and parts of the FlexNet command shell,
  a separate TALK function, sysop privileges. _Affected:_ node users and sysops.
  _Workaround:_ use the configuration file for administration.
- **FIND** without node port SSIDs reports only what your own node knows. With port
  SSIDs a `found via` answer is a hint: it may not belong to your request.
- **Conversation channels** need node port SSIDs. The `idle_minutes` limit applies to
  every session, with no exemption.
- **Automatic discovery** (port mode `a`): a user whose call was taken for a neighbour's
  announcement gets no node prompt for up to 30 seconds.
- **Same beacon twice** (node port SSIDs): the same unproto text sent over two ways through
  your node within a minute is passed on only once on each output port. Of many identical
  copies, at most 30 pass in 30 seconds.
- **Routing loops:** some slow loops of unproto frames are not stopped. _Workaround:_ check
  your static routes; FluxNet warns about a route through your own station.
- **Repeated twice:** a frame heard on two ports that both repeat can be sent twice. With
  node port SSIDs this is stopped for unproto frames only. _Workaround:_ repeat on only one
  of two ports that hear the same stations.
- **FlexNet route files (`.FPR`) cannot be imported.** Enter static routes as `[[route]]`.
- **Restarts:** without node port SSIDs the list of heard stations is lost, and each
  station has to be heard again. With port SSIDs it is saved only on an orderly stop.

## DAMA and port modes

- DAMA master and slave were checked over AXUDP and in simulation, not on radio. A DAMA slave
  disconnects without sending DISC.
- **Slow DAMA channels** (from simulation, not from radio): when the master needs longer than
  FluxNet's DAMA timer (90 seconds or more) to come round, FluxNet asks extra questions. If it
  needs several times as long, the link is dropped. With frame loss, a call that is being set
  up can now and then be dropped again right away. _Workaround:_ call again.
- The port mode letters `p`, `t`, `r` and `z` are stored but have no effect.

## Links and IP

- **A call you break off** before it is established sends no DISC, for instance when you
  leave a `CONNECT` at the node prompt while the answer is on its way. The other station may
  think the connection is up and keep it until it gives up itself. In a DAMA simulation this
  was rare: 1 to 2 % of the runs with a broken-off call and lost frames. It has not been
  seen on radio.
- **Datagrams out of order** (AXUDP, AXIP): when one overtakes another, a late old
  acknowledgement looks like an error and the link is dropped. _Workaround:_ connect again.
- **Both nodes call at once and a packet is overtaken** (AXUDP, AXIP): if the first, old call
  request arrives after its repeat has already set the link up, FluxNet disconnects and the link
  stays down for about 3 minutes. Seen only in a test that held a packet back on purpose.
  _Workaround:_ wait; FluxNet calls again.
- **"Please wait" (RNR)** has not been checked on radio or against FlexNet.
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
  the profile to `legacy` yourself (manual §6.4); a tray station otherwise runs without
  support for FlexNet programs and warns.
- **Two connections joined by a FlexNet program** (cross-connect): FluxNet passes data from
  one to the other without asking the sender to wait, so it can pile up when the other side
  is slow.
- **Windows fixes of this release** were tried in Windows 11 virtual machines with test builds,
  not yet with the released installer and not on a real PC. FlexNet programs connecting to a
  neighbour node were checked with a test program, not with Paxon.
- **Windows service:** it starts some minutes after boot (4 to 11 in the test machines).
- **Linux service:** the fix for the error at `systemctl stop` was tried in a container, not
  yet under systemd on a real machine.
- **Old `flux_flexapi` with a new station:** after 200 received frames on a connection the
  other station is told to wait, and stays waiting. _Workaround:_ use both from the same
  release.
- **Host mode:** most TNC parameters are stored but change nothing. Windows has no
  pseudo-terminals; use TCP.
- **Configuration:** most unknown keys are ignored without a warning, so check spelling.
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
