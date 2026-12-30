# FluxNet as a Windows service

Elixir/Erlang releases install as a Windows service via **`erlsrv`** (bundled with
the Erlang runtime), driven by the release's `bin\fluxnet.bat`.

## Install

From an **elevated** Command Prompt, in the release directory (e.g.
`C:\fluxnet` after copying `_build\prod\rel\fluxnet`):

```bat
rem 1. Register the service. Elixir's release script runs
rem    erlsrv add "fluxnet_fluxnet" -name fluxnet@127.0.0.1 ... -args_file vm.args
bin\fluxnet.bat install

rem 2. erlsrv.exe lives in the bundled runtime (erts-<vsn>\bin; the version is the
rem    first word of releases\start_erl.data). Give the service its config and data
rem    paths, a graceful stop and a working dir:
set ERLSRV=%CD%\erts-17.1\bin\erlsrv.exe
"%ERLSRV%" set fluxnet_fluxnet -env "FLUXNET_CONFIG=C:\fluxnet\station.toml" -env "FLUXNET_DATA=C:\fluxnet\data" -workdir "C:\fluxnet\data" -stopaction "init:stop()."

rem 3. Start it (it also starts at every boot):
"%ERLSRV%" start fluxnet_fluxnet

rem 4. Delayed automatic start, and restarts if it fails. NAME is the Windows
rem    service name erlsrv generated (reg query below), e.g. fluxnet01dd...
sc config NAME start= delayed-auto
sc failure NAME reset= 86400 actions= restart/15000/restart/30000/restart/60000//0
sc failureflag NAME 1
```

Step 4 matters. Right after boot Windows 11 hands out a service's internal name as
its display name for some seconds (measured: about 20 s), and `erlsrv` looks its
settings up under the display name. With the ordinary automatic start that `install`
sets, the service therefore fails at boot ("Could not get registry keys for erlang
service"), although starting it by hand works. Delayed automatic start comes later,
a few minutes after Windows.

erlsrv knows the service as **`fluxnet_fluxnet`** (`<release>_<release>`, as Elixir's
`bin\fluxnet.bat install` registers it); that is also its **display name** in the
Services console. Its **Windows service name** (what `sc.exe` and PowerShell's
`-Name` use) is different: erlsrv generates it when the service is added, from the
display name without its `_…` suffix plus the creation time in hex, e.g.
`fluxnet01dd6d7cd4e3e3e0`. It changes with every new registration. To find it:

```bat
reg query "HKLM\SOFTWARE\Ericsson\Erlang\ErlSrv\1.1\fluxnet_fluxnet" /v InternalServiceName
```

or address the service by display name, e.g. in PowerShell
`Get-Service -DisplayName fluxnet_fluxnet | Stop-Service`. Manage it with erlsrv:

```bat
"%ERLSRV%" stop fluxnet_fluxnet
"%ERLSRV%" start fluxnet_fluxnet
"%ERLSRV%" remove fluxnet_fluxnet    rem stops it first, then unregisters it
"%ERLSRV%" list fluxnet_fluxnet      rem show its options
```

or with the Services console. `bin\fluxnet.bat` has **no** `remove` command, and
`bin\fluxnet.bat start` runs a *separate foreground node*, not the service.
`bin\fluxnet.bat stop`/`rpc`/`remote` do reach the service's node
(`fluxnet@127.0.0.1`); a node stopped that way leaves the service "stopped".

Notes:
- Pass `FLUXNET_CONFIG`/`FLUXNET_DATA` with `erlsrv set ... -env` (step 2). `install`
  hands erlsrv only the `RELEASE_*` variables, and the service does not run
  `env.bat`. `-env` edits only the variables listed, so the `RELEASE_*` ones are
  kept, and it needs no reboot. A machine-wide `setx /M` variable may not reach
  the service until Windows restarts.
- The FluxNet installer (`FluxNet-Setup-x64.exe`, "Run as a Windows service")
  does steps 1–3 for you, and on upgrade or uninstall stops and removes the old
  service first.
- The KISS transport is typically TCP to a soundmodem/Direwolf, or `type = "serial"`
  with `serial = "COM3"` in `station.toml`.
- The release is native — build it on Windows (or with a matching build host).
- The service runs the node as `-name fluxnet@127.0.0.1`, with epmd and
  distribution bound to loopback (`rel/vm.args.eex`, read by `erlsrv` too). See
  "Erlang distribution is loopback-only" in `deploy/README.md` (source tree).
