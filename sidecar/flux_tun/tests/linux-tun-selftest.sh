#!/usr/bin/env bash
# Real-TUN self-test of flux_tun's Linux backend (needs root to set up, then
# runs flux_tun as an unprivileged user, as an installed station would):
#   1. create a persistent TUN owned by that user (what the installer does),
#      give it 10.250.0.1/30, MTU 576, up;
#   2. as the user: spawn flux_tun, attach (CONFIG), inject an ICMP echo request
#      from 10.250.0.2 to 10.250.0.1 (PACKET), and expect the kernel's echo
#      reply back as a PACKET — the device is attached with no privilege.
#   3. attaching to a device the user does not own must be refused (STATE 2).
# Usage (as root): sidecar/flux_tun/tests/linux-tun-selftest.sh <flux_tun binary> [user]
set -euo pipefail
exe=$(readlink -f "${1:?usage: linux-tun-selftest.sh <flux_tun binary> [user]}")
user=${2:-nobody}
here=$(cd "$(dirname "$0")" && pwd)
dev=fxtest0
cleanup() { ip link del "$dev" 2>/dev/null || true; ip link del fxroot0 2>/dev/null || true; }
trap cleanup EXIT
cleanup

ip tuntap add dev "$dev" mode tun user "$user"
ip addr add 10.250.0.1/30 dev "$dev"
ip link set "$dev" mtu 576 up
sysctl -qw "net.ipv6.conf.$dev.disable_ipv6=1" 2>/dev/null || true
# a device owned by root, for the refusal case
ip tuntap add dev fxroot0 mode tun user root

# The checkout may sit under a home directory the user cannot enter (CI):
# run copies from a world-readable temporary directory.
tmp=$(mktemp -d)
trap 'cleanup; rm -rf "$tmp"' EXIT
install -m 0755 "$exe" "$tmp/flux_tun"
install -m 0644 "$here/tun_driver.py" "$tmp/tun_driver.py"
chmod 0755 "$tmp"
runuser -u "$user" -- python3 -I "$tmp/tun_driver.py" linux "$tmp/flux_tun" "$dev" fxroot0
