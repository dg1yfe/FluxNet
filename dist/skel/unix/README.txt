FluxNet — packet-radio station (self-contained bundle)
======================================================

Everything needed to run FluxNet is in THIS directory. Copy it to the target
machine (anywhere you like), edit station.toml, and run it. No Elixir, Erlang or
Rust install is required on the target — the Erlang runtime and the native code
are bundled inside fluxnet/.

1. Edit the config
     station.toml           your callsign, the TNC/soundmodem transport, timing.

2. Run it (foreground; Ctrl-C to stop)
     ./start

     Remote shell into it:  ./console
     Stop it:               ./stop        (from another terminal)
     Web console:           http://localhost:8080   (bundled; up once the daemon is)

3. Always-on?
     Install as a system service (systemd / launchd) — see service/README.txt.

Contents
  fluxnet/        the station daemon: bundled Erlang runtime + the native NIF
  station.toml    your config (edit this)
  start stop console   relocatable run scripts
  flux_rawfd      AXIP raw-socket helper (only if built; needs elevated privileges)
  flux_as296      AATiS AS296 USB modem sidecar (spawned by an as296 [[port]]; on
                  Linux it needs a udev rule, see the user manual)
  flux_tun        IP-over-AX.25 TUN sidecar (spawned by an [ip] section; Linux:
                  needs a persistent TUN device; see the user manual)
  flux_tun_helper macOS only: creates the utun for flux_tun; make it setuid root
                  and write /etc/fluxnet/tun.conf (see the user manual)
  flux_pty        host-mode pseudo-tty sidecar (spawned by a [[hostmode]] entry
                  with a pty path; see the user manual)
  THIRD-PARTY-NOTICES.md   licences of bundled third-party code
  service/        system-service install templates
  VERSION         build stamp (version / os / arch / date)
