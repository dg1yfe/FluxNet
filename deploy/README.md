# Running FluxNet as an always-on service

FluxNet ships an OTP release, **`fluxnet`**, that runs the station daemon
(`flux_station`: the KISS channel + an optional digipeater) supervised and
restart-safe, together with the **web console** (`flux_web`, on
`http://localhost:8080`). The channel reconnects on its own, so the service rides
out the TNC/soundmodem restarting.

## 1. Build the release

```console
$ cd fluxnet
$ mix deps.get
$ MIX_ENV=prod mix release
# → _build/prod/rel/fluxnet
```

Copy `_build/prod/rel/fluxnet` to the target host (e.g. `/opt/fluxnet`). The
release bundles the Erlang runtime and the compiled Rust NIF — no Elixir/Rust
toolchain needed on the target.

> Cross-platform note: a release is built **on the target OS/arch** (the BEAM and
> the NIF are native). Build on Linux for Linux, macOS for macOS, Windows for
> Windows — or use `rustler_precompiled` + a matching build host.

## 2. Configure the station

Write a TOML config (see `FluxCore.Config` / the main README) and point the daemon
at it with environment variables:

- `FLUXNET_CONFIG` — path to `station.toml` (required for the daemon to start a station)
- `FLUXNET_DATA` — data directory for persisted state (default `~/.fluxnet`)

```toml
# /etc/fluxnet/station.toml
mycall   = "DB0XYZ-1"
digipeat = true          # run a digipeater on this channel

[transport]
type = "tcp"             # Direwolf/soundmodem KISS port, or type = "serial"
host = "127.0.0.1"
port = 8001
```

## 3. Run / install as a service

Foreground (test): `FLUXNET_CONFIG=/etc/fluxnet/station.toml bin/fluxnet start`
(`bin/fluxnet.bat start` on Windows). Then per platform:

- **Linux (systemd):** see [`systemd/fluxnet.service`](systemd/fluxnet.service) —
  copy to `/etc/systemd/system/`, then `systemctl enable --now fluxnet`.
- **macOS (launchd):** see [`launchd/de.eligs.fluxnet.plist`](launchd/de.eligs.fluxnet.plist) —
  copy to `~/Library/LaunchAgents/` (or `/Library/LaunchDaemons/`) and `launchctl load` it.
- **Windows (erlsrv):** see [`windows/README.md`](windows/README.md) — the release
  provides `bin\fluxnet.bat install` which registers a Windows service via `erlsrv`.

Dev shortcut (no release): `mix flux.station --config station.toml`.

**Erlang distribution is loopback-only.** The release runs as the long-named node
`fluxnet@127.0.0.1` (`rel/env.sh.eex`, `rel/env.bat.eex`). epmd and the node's
distribution listener bind 127.0.0.1 (`rel/vm.args.eex`: `-env ERL_EPMD_ADDRESS
127.0.0.1`, `-kernel inet_dist_use_interface {127,0,0,1}`). So `stop`, `remote`
and `rpc` work only on the same host, and nothing listens on a LAN interface,
which also avoids the Windows Firewall prompt for "Erlang". An epmd that was
already running beforehand keeps its old address. Override with
`RELEASE_DISTRIBUTION`/`RELEASE_NODE` if you really need remote access.
