# flxapi32 — clean-room `Flxapi32.dll` (FlexNet client API)

The **client** half of the FlexNet API. FlexNet terminal/monitor apps (Paxon,
flextalk, FLEXCTL) don't call the kernel directly — they `LoadLibrary`
**`flxapi32.dll`** and `GetProcAddress` a set of `__cdecl` exports, which reach the
kernel over a named shared-memory mailbox. FluxNet's [`flux_flexapi`](../flux_flexapi)
sidecar already implements the **server** end; this crate is the matching **client**
DLL, so an unmodified app loads *this* and reaches the FluxNet core — with **no
proprietary FlexNet code on the machine**.

Built **32-bit** (`i686-pc-windows-msvc`): it is loaded into 32-bit client
processes, so it must match their bitness. The 64-bit `flux_flexapi` server talks to
it over the bitness-neutral shared-memory mailbox.

## How clients find us — *as Paxon does it (`GeraetFlexnetU.pas`)*

```
HKLM\Software\FlexNet  value "Home" (REG_SZ)  →  LoadLibraryExA("<Home>\flxapi32.dll")
                                              →  GetProcAddress(<name>) × 40
```

So the installer writes `HKLM\Software\FlexNet\Home = <FluxNet install dir>` (only if
absent — never clobbering a real FlexNet) and drops this DLL there. Paxon also opens
the FlexNet named objects directly (`FlexNet QSO Data` / `QSO State Change` /
`Connect Request` / `Unproto Received` / `Channel State` / `Trace Data` / `Node
Frame` / `Digi`) — exactly the set `flux_flexapi` serves.

## Export contract

The original DLL exports **85** names; we export all 85 (clients bind by name —
Paxon, FLEXCTL and flextalk all use `GetProcAddress`, so ordinals are not pinned; a
`.def` can pin them later if a by-ordinal client appears). Paxon binds **40** of
them, all connected-mode: `ax_init/ax_exit`, `build_frame/build_call/strcall`,
`l2_connect/l2_fconnect/l2_get_sabm`, `l2_send_ui/l2_get_ui`,
`l2_ialloc/l2_send_f/l2_send_frame/l2_send_char/l2_puts/l2_printf`,
`l2_get_i/l2_get_f/l2_get_qnum`, `l2_set_pid/l2_bef`, the `l2_*_monitor` set,
`l2_stat/l2_check_path`, `ch_state/ch_active/chused`,
`get_ch*/get_ident/get_stat/get_tic/get_txdelay`, `calibrate/appl_watchdog/flxdbg`,
`l1_version/l2_version`.

## Status

- **Milestone 1 — surface.** All 85 exports present as `__cdecl` stubs (resolved
  "DLL nicht gefunden"; a client loads us and binds every symbol).
- **Milestone 2a (this commit) — the kernel-loaded path.** The mailbox client
  ([`mailbox.rs`]) is live: it opens the server's bare-named objects, checks the
  `FlexNet-Controller` liveness mutex (returns "no kernel" instead of launching
  FLEXCTL if it's absent), and drives `flexnet_call`. Real bodies: `ax_init`/
  `ax_exit`, `l2_version`, and the channel/status readouts (`ch_state`/`ch_active`/
  `get_ident`/`get_chbaud`/`get_chmode`/`get_txdelay`/`l2_stat`/`l2_check_path`/
  `l2_bef`) — enough for a client to see the kernel + its channels. (`l2_version`
  needed a matching server handler, added to `flux_flexapi`.)
- **Milestone 2b — every export (F1).** All 85 exports have real bodies that
  reproduce the 2000-build wrapper on the NT path: command number, request layout and
  size, reply size, local post-processing (`l2_get_ui`/`l2_get_monitor` pointer
  fix-ups, the monitor cache, `l2_printf` via `wvsprintfA`). Local helpers
  (`build_call`/`strcall`/`strpath`/`calc_crc`/`check_crc`/`dtexp`) are in
  [`codec.rs`](src/codec.rs) (unit-tested). Two defensive deviations: `l2_get_i`
  returns NULL for a zero-length record, and `l2_get_monitor` returns NULL for an
  all-zero header, so a server that answers "ok" on an empty queue cannot spin a
  client's drain loop.
- **Still stubbed.** The `axr_*` route-region family (10 exports, return 0). The
  original reads the `flexnet_routes` shared region locally, so `build_frame`'s
  route update and `l2_get_sabm`/`l2_get_ui`'s `axr_store_route` side effects are
  skipped. The Win9x-only `drvsegs`/`device_vector` return 0, as the original does
  on NT. `nodpl(sel)` asks the server (opcode 0x2E) and returns its record or NULL;
  `nodpl(0x5A2)`, which service modules call before `ax_init`, only sets a flag.
- **Paxon lab (ARM64 guest, release 41991936684).** Connect, RX data, UI send, and
  recovery from a station restart work. TX data, disconnect and monitor RX need
  server changes: the `l2_send_frame` record decode, `l2_bef` func 4, and the
  monitor record.

## Finding the server (namespace contract)

The client follows the rule in [`flux_flexapi/README.md`](../flux_flexapi/README.md)
("Object names and sessions"; the server's names are in `flux_flexapi/src/names.rs`).
It probes three profiles in this order and uses the first one whose presence mutex opens:

| profile | presence | prefix | mailbox lock (`CreateMutexA`) | typical station |
|---|---|---|---|---|
| `nt` | `Global\FlexNet Kernel` | `Global\` | `Global\FlexNet API Lock` (the 2002 client's name) | `[flexapi] profile = "nt"`, as a service or elevated |
| `global-legacy` | `Global\FlexNet-Controller` | `Global\` | `Global\FlexNet API Mutex` | legacy profile in session 0 (seen from a user session) |
| `local` | `FlexNet-Controller` | none | `FlexNet API Mutex` (the 2000 client's name) | tray launcher / `start.bat` in this session |

With no match there is no server. `FlexNet API RAM/Request/Reply` take the profile's
prefix. Every client of one server must take the same lock, so the lock follows the
profile and is never mixed. The probe re-runs on every reconnect.
`FLUX_FLXAPI_NAMESPACES` (`nt`, `global-legacy`, `global` = both global ones, `local`)
overrides the order (diagnostics only).

`ax_init` does not mirror the 2002 client's `FindWindowA("FlexNet Control")` +
launch-`flexctl.exe` step: the presence mutex finds the server in every profile,
including a session-0 station whose window `FindWindowA` cannot see.

## Mailbox robustness

Per call: `ResetEvent(Reply)` before the request (a left-over signal must not
complete the next call), then wait in 50 ms slices until **our** reply is complete
(`cmd` cleared, `ack == req id`, `cmd_echo == cmd`), re-checking the server's
presence between slices. Request id = `GetCurrentThreadId()`. A dead server ends a
call at once; a call that finds the server gone reconnects (re-probing the
namespaces) and replays `ax_init` if the app had initialised; a timeout drops the
connection. Unit-tested against a simulated server (`cargo test`).

## Debug log (off by default)

One line per API call (export, arguments, result) plus mailbox events:
`setx FLUX_FLXAPI_LOG C:\Temp\flxapi32.log` (or `1` for `%TEMP%\flxapi32.log`), or
`reg add HKCU\Software\FluxNet\flxapi32 /v LogFile /t REG_SZ /d C:\Temp\flxapi32.log`.

## Lab build on a non-Windows host

`./build-lab-i686-gnu.sh` cross-builds the DLL with MinGW (`i686-pc-windows-gnu`) for
testing in a VM. Releases stay `i686-pc-windows-msvc` (below). See the script for
the SJLJ/`_Unwind_Resume` quirk.

## Build

Built by [`dist/build.ps1`](../../dist/build.ps1) (`rustup target add
i686-pc-windows-msvc` + a static-CRT `cargo build`) and staged into the bundle next
to `flux_flexapi.exe`; the NSIS installer packages it and writes the `Home` pointer.
