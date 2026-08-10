# flux_web — the FluxNet operator console

A **Phoenix LiveView** dashboard showing live station state — channels, links/QSOs,
the monitor stream, and node/router status — plus a live **trace view** (`/trace`),
the FluxNet analog of `flxtrace`. This is FluxNet's **cross-platform** UI (any
browser); on Windows the native tray app (`flux_tray`, planned) fronts it, and it's
separate from the drop-in FLEXCTL compatibility (that reuses FlexNet's own UI via
the `flux_flexapi` shim).

## Views

- **`/`** — the dashboard: channels, links, a short monitor tail, node status.
- **`/trace`** — the full frame trace: every AX.25 frame heard on the channel,
  newest first, streamed live over `Phoenix.PubSub` (pause / clear).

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
- ✅ **Trace view** (`/trace`) — `FluxWeb.Trace` taps the station channel's monitor
  (transport-agnostic `{:monitor, pid}`) and fans heard frames out over
  `Phoenix.PubSub`; verified in a running release (frames injected as a transport
  would deliver them appear on the page). The dashboard's monitor tail shares the
  same tap.
- ⏳ **Browser live-update** (the `LiveSocket` connect) is wired with the prebuilt
  Phoenix/LiveView JS served straight from the deps (no bundler), but is **pending
  real-browser validation** (server-side render + PubSub push are tested).
- ⏳ **Station instrumentation** — live `L2.Link`s are still not exposed (the links
  table reads empty); the monitor tap is now done (above). Frame *direction* isn't
  labelled yet: transports monitor received frames only, so the trace shows what
  was heard.
- ⏳ **Controls** — read-only for now; connect/disconnect, params, node start/stop,
  and route editing come next.

## Clean-room

Original FluxNet work — a modern console *informed by* what FlexNet's FLEXCTL
exposes functionally, not reverse-engineered from it.
