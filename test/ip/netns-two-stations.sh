#!/usr/bin/env bash
# IP over AX.25 between two real FluxNet stations on Linux, each with its own
# host network namespace and a real TUN device (test plan item 3).
#
#   nsa: TUN fxa 44.0.0.1  <-> station A (N0AAA-10) --AXUDP over veth--> station B (N0BBB-10) <-> TUN fxb 44.0.0.2 :nsb
#
# A has a static route to 44.0.0.2 via N0BBB-10; B has none and learns A from
# A's first datagram. Then `ping` from nsa to 44.0.0.2 must get replies: echo
# request out through A as UI frames with PID 0xCC, the reply back by learning.
#
# Needs root (namespaces, TUN creation); the stations run unprivileged as
# <user>, attached to persistent TUNs that user owns — as an install would set
# them up.
#
# Usage (as root): test/ip/netns-two-stations.sh <release dir> <flux_tun binary> <user> [ui|vc]
#   <release dir> = _build/prod/rel/fluxnet (MIX_ENV=prod mix release)
#   vc: A's route is connected mode and both carry every protocol over the link
#       (vc_all), so the ping goes over an AX.25 link; B answers over that link.
set -euo pipefail
rel=$(readlink -f "${1:?usage: netns-two-stations.sh <release dir> <flux_tun> <user>}")
tun=$(readlink -f "${2:?flux_tun binary}")
user=${3:?user}
mode=${4:-ui}
case "$mode" in
  ui) vc_all=false ;;
  vc) vc_all=true ;;
  *) echo "mode must be ui or vc"; exit 2 ;;
esac
work=$(mktemp -d)
chmod 0755 "$work"

cleanup() {
  for ns in nsa nsb; do
    if [ -f "$work/$ns.pid" ]; then kill "$(cat "$work/$ns.pid")" 2>/dev/null || true; fi
    ip netns pids "$ns" 2>/dev/null | xargs -r kill 2>/dev/null || true
    ip netns del "$ns" 2>/dev/null || true
  done
  rm -rf "$work"
}
trap cleanup EXIT

# --- namespaces, veth for AXUDP, a TUN per host ---------------------------------
ip netns add nsa
ip netns add nsb
ip link add va type veth peer name vb
ip link set va netns nsa
ip link set vb netns nsb
for ns in nsa nsb; do ip -n "$ns" link set lo up; done
ip -n nsa addr add 10.99.0.1/24 dev va
ip -n nsb addr add 10.99.0.2/24 dev vb
ip -n nsa link set va up
ip -n nsb link set vb up

setup_tun() { # ns dev addr peer
  ip -n "$1" tuntap add dev "$2" mode tun user "$user"
  ip -n "$1" addr add "$3/32" dev "$2"
  ip -n "$1" link set "$2" mtu 256 up
  ip -n "$1" route add "$4/32" dev "$2"
  ip netns exec "$1" sysctl -qw "net.ipv6.conf.$2.disable_ipv6=1" || true
}
setup_tun nsa fxa 44.0.0.1 44.0.0.2
setup_tun nsb fxb 44.0.0.2 44.0.0.1

# --- station configs ------------------------------------------------------------
cat > "$work/a.toml" <<TOML
mycall = "N0AAA"
[[port]]
type  = "axudp"
port  = 10093
peers = ["10.99.0.2:10093"]
[ip]
address    = "44.0.0.1"
call       = "N0AAA-10"
tun        = "fxa"
executable = "$tun"
vc_all     = $vc_all
[[ip.route]]
dest = "44.0.0.2"
via  = "N0BBB-10"
mode = "$mode"
TOML
cat > "$work/b.toml" <<TOML
mycall = "N0BBB"
[[port]]
type  = "axudp"
port  = 10093
peers = ["10.99.0.1:10093"]
[ip]
address    = "44.0.0.2"
call       = "N0BBB-10"
tun        = "fxb"
executable = "$tun"
vc_all     = $vc_all
TOML
chmod 0644 "$work"/*.toml

start() { # ns name
  mkdir -p "$work/$2-data"
  chown "$user" "$work/$2-data"
  ip netns exec "$1" runuser -u "$user" -- env HOME="$work/$2-data" \
    FLUXNET_CONFIG="$work/$2.toml" FLUXNET_DATA="$work/$2-data" \
    RELEASE_COOKIE=ipnetns "$rel/bin/fluxnet" start >"$work/$2.log" 2>&1 &
  echo $! >"$work/$1.pid"
}
start nsa a
start nsb b

# --- wait for both TUNs to be attached, then ping --------------------------------
up() { grep -q "TUN up" "$work/$1.log" 2>/dev/null; }
for _ in $(seq 1 60); do up a && up b && break; sleep 1; done
if ! (up a && up b); then
  echo "stations did not attach their TUNs"; tail -n 30 "$work"/a.log "$work"/b.log; exit 1
fi

if ! ip netns exec nsa ping -c 3 -W 10 44.0.0.2; then
  echo "ping failed"; tail -n 40 "$work"/a.log "$work"/b.log; exit 1
fi
if [ "$mode" = vc ] && ! grep -q "IP link to N0BBB-10 up" "$work/a.log"; then
  echo "vc mode: the ping did not go over an AX.25 link"; tail -n 40 "$work"/a.log; exit 1
fi
echo "IP over AX.25 between two stations ($mode mode): OK"
