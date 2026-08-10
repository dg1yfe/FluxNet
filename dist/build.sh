#!/usr/bin/env bash
# Stage the current-OS FluxNet artifacts into dist/out/<os>/ (Linux/macOS).
# On Windows, run the equivalent steps in dist/README.md (a build.ps1 companion).
set -euo pipefail
cd "$(dirname "$0")/.."   # umbrella root

case "$(uname -s)" in
  Linux)  OS=linux  ;;
  Darwin) OS=macos  ;;
  *) echo "build.sh stages the Unix build; on Windows follow dist/README.md" >&2; exit 1 ;;
esac
OUT="dist/out/$OS"
rm -rf "$OUT"; mkdir -p "$OUT"

echo "==> BEAM release (bundles ERTS + the NIF)"
MIX_ENV=prod mix release --overwrite
cp -R _build/prod/rel/fluxnet "$OUT/fluxnet"

echo "==> flux_rawfd (AXIP helper)"
cargo build --release --manifest-path sidecar/flux_rawfd/Cargo.toml
cp sidecar/flux_rawfd/target/release/flux_rawfd "$OUT/flux_rawfd"

echo "==> config + service unit"
cp dist/station.toml.example "$OUT/station.toml"
[ "$OS" = linux ] && cp deploy/systemd/fluxnet.service "$OUT/"
[ "$OS" = macos ] && cp deploy/launchd/de.eligs.fluxnet.plist "$OUT/"

echo "==> staged into $OUT"
ls -la "$OUT"
