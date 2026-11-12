#!/usr/bin/env bash
# Stage a self-contained FluxNet bundle for the current OS into
#     dist/out/fluxnet-<version>-<os>-<arch>/   (+ a matching .tar.gz)
#
# The bundle is copy-and-run: it carries the BEAM release (with a bundled Erlang
# runtime + the native NIF), the config, relocatable run scripts, the AXIP helper
# and a service template. Copy the directory (or the tarball) to the target host,
# edit station.toml, and run ./start. Nothing else needs installing there.
#
# Per-OS: a release + the sidecars are native, so build on the target OS/arch
# (Linux on Linux, macOS on macOS; Windows uses dist/build.ps1).
set -euo pipefail
cd "$(dirname "$0")/.."          # umbrella root
skel="dist/skel/unix"

case "$(uname -s)" in
  Linux)  OS=linux;  SVC=deploy/systemd/fluxnet.service ;;
  Darwin) OS=macos;  SVC=deploy/launchd/de.eligs.fluxnet.plist ;;
  *) echo "build.sh stages the Unix bundle; on Windows run dist\\build.ps1" >&2; exit 1 ;;
esac
ARCH=$(uname -m)

echo "==> BEAM release (bundles ERTS + the NIF)"
MIX_ENV=prod mix release --overwrite >/dev/null

VSN=$(ls _build/prod/rel/fluxnet/releases | grep -E '^[0-9]' | head -1)
BUNDLE="fluxnet-${VSN}-${OS}-${ARCH}"
OUT="dist/out/$BUNDLE"
rm -rf "$OUT"; mkdir -p "$OUT/service"

cp -R _build/prod/rel/fluxnet "$OUT/fluxnet"

echo "==> flux_rawfd (AXIP helper)"
cargo build --release --manifest-path sidecar/flux_rawfd/Cargo.toml >/dev/null
cp sidecar/flux_rawfd/target/release/flux_rawfd "$OUT/flux_rawfd"

echo "==> flux_as296 (AATiS AS296 USB modem sidecar)"
# hidapi backends: pure Rust on Linux (hidraw, no libudev); the C IOHIDManager
# backend on macOS (needs the Xcode command-line tools).
cargo build --release --manifest-path sidecar/flux_as296/Cargo.toml >/dev/null
cp sidecar/flux_as296/target/release/flux_as296 "$OUT/flux_as296"

echo "==> flux_tun (IP over AX.25 TUN sidecar)"
cargo build --release --manifest-path sidecar/flux_tun/Cargo.toml >/dev/null
cp sidecar/flux_tun/target/release/flux_tun "$OUT/flux_tun"
if [ "$OS" = macos ]; then
  # The utun helper: the operator makes it setuid root (README, user manual).
  cp sidecar/flux_tun/target/release/flux_tun_helper "$OUT/flux_tun_helper"
fi

echo "==> flux_pty (host-mode pseudo-tty sidecar)"
cargo build --release --manifest-path sidecar/flux_pty/Cargo.toml >/dev/null
cp sidecar/flux_pty/target/release/flux_pty "$OUT/flux_pty"

echo "==> config, run scripts, service template, docs"
cp dist/station.toml.example "$OUT/station.toml"
cp "$skel/start" "$skel/stop" "$skel/console" "$OUT/"
chmod +x "$OUT/start" "$OUT/stop" "$OUT/console"
cp "$skel/README.txt" "$OUT/README.txt"
cp THIRD-PARTY-NOTICES.md "$OUT/THIRD-PARTY-NOTICES.md"
cp "$skel/service-README.txt" "$OUT/service/README.txt"
cp "$SVC" "$OUT/service/"

printf 'fluxnet %s (%s-%s)  built %s\n' \
  "$VSN" "$OS" "$ARCH" "$(date -u +%Y-%m-%dT%H:%MZ)" > "$OUT/VERSION"

echo "==> tarball"
( cd dist/out && tar czf "$BUNDLE.tar.gz" "$BUNDLE" )

echo "==> staged: $OUT"
echo "         + dist/out/$BUNDLE.tar.gz"
ls -la "$OUT"
