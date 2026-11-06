#!/usr/bin/env bash
# Real-utun self-test of flux_tun's macOS backend (run with sudo; CI and
# local). As an installed station would be set up:
#   1. the setuid helper, root-owned, mode 4750, group of the test user;
#   2. /etc/fluxnet/tun.conf, root-owned: 10.250.0.1 <-> 10.250.0.2, MTU 256;
#   3. as the user: flux_tun asks the helper for the utun, adopts the passed
#      descriptor, gets the OS's echo reply to an injected echo request, and
#      reads a datagram the host sends to 10.250.0.2;
#   4. a group-writable tun.conf must make the helper refuse.
# Refuses to run if /etc/fluxnet/tun.conf exists already (it is never
# overwritten).
# Usage: sudo sidecar/flux_tun/tests/macos-utun-selftest.sh <flux_tun> <flux_tun_helper> <user>
set -euo pipefail
exe=${1:?usage: macos-utun-selftest.sh <flux_tun> <flux_tun_helper> <user>}
helper=${2:?flux_tun_helper}
user=${3:?user}
here=$(cd "$(dirname "$0")" && pwd)
conf=/etc/fluxnet/tun.conf
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 2; }
[ -e "$conf" ] && { echo "$conf exists; not touching it"; exit 2; }

tmp=$(mktemp -d /tmp/fluxtun.XXXXXX)
made_dir=no
[ -d /etc/fluxnet ] || { mkdir /etc/fluxnet; made_dir=yes; }
cleanup() {
  rm -f "$conf"
  [ "$made_dir" = yes ] && rmdir /etc/fluxnet 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

chown root:wheel /etc/fluxnet && chmod 0755 /etc/fluxnet
cat >"$conf" <<CONF
# flux_tun self-test
address = 10.250.0.1
peer    = 10.250.0.2
mtu     = 256
CONF
chown root:wheel "$conf" && chmod 0644 "$conf"

chmod 0755 "$tmp"
install -m 0755 "$exe" "$tmp/flux_tun"
install -o root -g "$(id -gn "$user")" -m 4750 "$helper" "$tmp/flux_tun_helper"
install -m 0644 "$here/tun_driver.py" "$tmp/tun_driver.py"

as_user() { sudo -u "$user" env FLUX_TUN_HELPER="$tmp/flux_tun_helper" python3 -I "$tmp/tun_driver.py" macos "$tmp/flux_tun" "$@"; }
as_user

chmod 0664 "$conf"
as_user refuse
echo "flux_tun macOS self-test (helper + utun): OK"
