FluxNet - packet-radio station (self-contained bundle)
======================================================

Everything needed to run FluxNet is in THIS folder. Copy it to the target PC
(anywhere you like), edit station.toml, and run it. No Elixir, Erlang or Rust
install is required - the Erlang runtime and the native code are bundled inside
fluxnet\.

EASIEST - double-click
    flux_launcher.exe    Starts the station hidden and puts a flux-capacitor
                         icon in the system tray. Right-click the icon for a
                         menu (Open Console / Start / Stop / Edit station.toml / Quit); double-click
                         it to open the web console.

Command line
    start.bat            start the station (opens a console window)
    stop.bat             stop it
    console.bat          remote shell into the running node
    Web console          http://localhost:8080   (bundled; up once the daemon is)

Does not start?
    The reason is in last-error.txt next to station.toml (or, if FluxNet may
    not write there, in %LOCALAPPDATA%\FluxNet); the tray launcher shows it.

Runs with a warning?
    An extra (FlexNet API, IP, host mode, web console, AS296 helper) failed.
    The ports and the node run on; the same file says what is missing and why.

Always-on?
    Install as a Windows service (erlsrv) - see service\README.md.

Run unmodified FlexNet apps (FLEXCTL, ...)?
    The FlexNet-API shim flux_flexapi.exe is included. Set, in station.toml:
        [flexapi]
        executable = "<full path to this folder>\flux_flexapi.exe"
    Then launch your existing FLEXCTL; it finds the shim as the kernel. The
    original flexkrnl.exe service must be stopped and disabled.
    FlexNet apps (Paxon, ...) load <Home>\flxapi32.dll, Home from the 32-bit
    registry view. Without the installer, set it yourself (elevated prompt;
    note the old value first with: reg query "HKLM\SOFTWARE\FlexNet" /v Home /reg:32):
        reg add "HKLM\SOFTWARE\FlexNet" /v Home /t REG_SZ /d "<full path to this folder>" /f /reg:32

Contents
  fluxnet\            the station daemon: bundled Erlang runtime + the native NIF
  flux_launcher.exe   double-click launcher (tray app)
  flux_flexapi.exe    FlexNet-API compatibility shim (spawned by the station)
  flux_as296.exe      AATiS AS296 USB modem sidecar (spawned by an as296 [[port]];
                      do not run FlexNet's as296.dll at the same time)
  flux_tun.exe        IP-over-AX.25 sidecar (spawned by an [ip] section; creates a
                      Wintun adapter, so only in the Windows service)
  wintun.dll          Wintun driver DLL by WireGuard LLC (licence: wintun-LICENSE.txt)
  THIRD-PARTY-NOTICES.md   licences of bundled third-party code
  station.toml        your config (edit this)
  start.bat stop.bat console.bat   run scripts
  service\            Windows service (erlsrv) install template
  VERSION             build stamp (version / os / arch / date)
