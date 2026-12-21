Install FluxNet as a system service (always-on)
===============================================

The run scripts (../start) are the quick way to run this bundle. For always-on
operation, install the OS service unit that ships in this folder.

The units expect THIS bundle folder at /opt/fluxnet, so its launcher is
/opt/fluxnet/fluxnet/bin/fluxnet and its config /opt/fluxnet/station.toml:

    sudo mv fluxnet-<version>-<os>-<arch> /opt/fluxnet

To keep it elsewhere, change the /opt/fluxnet paths in the unit to that folder.

Linux (systemd) — fluxnet.service
  1. sudo useradd -r -s /usr/sbin/nologin fluxnet    (the account it runs as;
     it must be able to read /opt/fluxnet)
  2. sudo cp fluxnet.service /etc/systemd/system/
  3. sudo systemctl enable --now fluxnet
  State goes to /var/lib/fluxnet (systemd creates it); the log is in the
  journal: journalctl -u fluxnet

macOS (launchd) — de.eligs.fluxnet.plist
  1. sudo chown -R "$USER" /opt/fluxnet    (runs as you; state, log and config
     stay in /opt/fluxnet: data/, fluxnet.log, fluxnet.err)
  2. cp de.eligs.fluxnet.plist ~/Library/LaunchAgents/
  3. launchctl load ~/Library/LaunchAgents/de.eligs.fluxnet.plist

(Only the unit for this OS is present in this folder.)
