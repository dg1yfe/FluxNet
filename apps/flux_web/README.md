# flux_web — the FluxNet operator console

A **Phoenix LiveView** dashboard showing live station state — channels, links/QSOs,
the monitor stream, and node/router status. This is FluxNet's **cross-platform**
UI (any browser); on Windows the native tray app (`flux_tray`, planned) fronts it,
and it's separate from the drop-in FLEXCTL compatibility (that reuses FlexNet's own
UI via the `flux_flexapi` shim).

## Run it

`flux_web` is an umbrella app; its endpoint (Bandit) starts with the app on
**http://localhost:8080**:

```sh
iex -S mix          # then open http://localhost:8080
```

It is also **bundled into the `fluxnet` release** (see the root `mix.exs`), so a
deployed station serves the console at the same URL with no extra process — there
the source is switched to `Station` automatically (`FLUX_WEB_PORT` overrides the
port). See `dist/README.md`.

## State sources

The dashboard polls a `FluxWeb.Source` (config `:flux_web, :source`):

- **`FluxWeb.Source.Demo`** (default) — canned data, so the console runs and demos
  with no station or RF.
- **`FluxWeb.Source.Station`** — reads a running FluxNet station via its registered
  processes (referenced by atom, so no hard dep on `flux_station`/`flux_node`).

## Status

- ✅ The dashboard **mounts and renders** the full snapshot (channels/links/monitor/
  node), with a 1 s refresh — unit-tested with `Phoenix.LiveViewTest`.
- ✅ **Bundled in the `fluxnet` release** and verified serving (HTTP 200, assets +
  LiveView JS) from a built release, reading the live `Station` source.
- ⏳ **Browser live-update** (the `LiveSocket` connect) is wired with the prebuilt
  Phoenix/LiveView JS served straight from the deps (no bundler), but is **pending
  real-browser validation**.
- ⏳ **Station instrumentation** — the `Station` source reports channel/node presence;
  exposing live `L2.Link`s and a monitor tap (ideally pushed over `Phoenix.PubSub`
  instead of polled) is the next step.
- ⏳ **Controls** — read-only for now; connect/disconnect, params, node start/stop,
  and route editing come next.

## Clean-room

Original FluxNet work — a modern console *informed by* what FlexNet's FLEXCTL
exposes functionally, not reverse-engineered from it.
