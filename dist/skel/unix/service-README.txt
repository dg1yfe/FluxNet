Install FluxNet as a system service (always-on)
===============================================

The run scripts (../start) are the quick way to run this bundle. For always-on
operation, install the OS service unit that ships in this folder. Point its paths
at THIS bundle's location (the unit templates default to /opt/fluxnet).

Linux (systemd) — fluxnet.service
  1. Edit fluxnet.service: set ExecStart and the FLUXNET_CONFIG / FLUXNET_DATA
     Environment= lines to this bundle's directory.
  2. sudo cp fluxnet.service /etc/systemd/system/
  3. sudo systemctl enable --now fluxnet

macOS (launchd) — de.eligs.fluxnet.plist
  1. Edit the plist: set ProgramArguments and the FLUXNET_CONFIG / FLUXNET_DATA
     paths to this bundle's directory.
  2. cp de.eligs.fluxnet.plist ~/Library/LaunchAgents/
  3. launchctl load ~/Library/LaunchAgents/de.eligs.fluxnet.plist

(Only the unit for this OS is present in this folder.) The service sets
FLUXNET_CONFIG to your station.toml and FLUXNET_DATA to a writable state dir.
