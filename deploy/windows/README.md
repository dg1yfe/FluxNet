# FluxNet as a Windows service

Elixir/Erlang releases install as a Windows service via **`erlsrv`** (bundled with
the Erlang runtime), driven by the release's `bin\fluxnet.bat`.

## Install

From an **elevated** Command Prompt, in the release directory (e.g.
`C:\fluxnet` after copying `_build\prod\rel\fluxnet`):

```bat
rem Point the daemon at your station config and data dir (machine-wide):
setx FLUXNET_CONFIG "C:\fluxnet\station.toml" /M
setx FLUXNET_DATA   "C:\fluxnet\data"        /M

rem Register + start the service (name "fluxnet"):
bin\fluxnet.bat install
bin\fluxnet.bat start
```

Manage it with `bin\fluxnet.bat stop` / `remove`, or the Services console. Under
the hood these call `erlsrv` to create the `fluxnet` service.

Notes:
- Set `FLUXNET_CONFIG`/`FLUXNET_DATA` **before** `install` so `erlsrv` captures
  them (or configure them on the service afterwards). A machine-wide service
  should use machine (`/M`) environment variables.
- The KISS transport is typically TCP to a soundmodem/Direwolf, or `type = "serial"`
  with `serial = "COM3"` in `station.toml`.
- The release is native — build it on Windows (or with a matching build host).
- The service runs the node as `-name fluxnet@127.0.0.1`, with epmd and
  distribution bound to loopback (`rel/vm.args.eex`, read by `erlsrv` too). See
  "Erlang distribution is loopback-only" in `deploy/README.md` (source tree).
