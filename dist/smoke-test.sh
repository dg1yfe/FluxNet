#!/usr/bin/env bash
# Smoke-test a Linux/macOS bundle tarball: unpack it into a temporary
# directory and run it without network access.
#   dist/smoke-test.sh dist/out/fluxnet-<ver>-<os>-<arch>.tar.gz
# Checks: the release launcher runs (version), the Erlang runtime starts and
# loads the flux_native NIF and crypto (eval), the run scripts and this OS's
# sidecars are there and executable, nothing Windows-only is in it.
set -euo pipefail
tgz=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar xzf "$tgz" -C "$tmp"
dir=$(find "$tmp" -mindepth 1 -maxdepth 1 -type d -name 'fluxnet-*' | head -1)
test -n "$dir" || { echo "no bundle directory in $tgz" >&2; exit 1; }
cd "$dir"

echo "==> launcher: version (as in the bundle's name)"
want=$(basename "$dir" | sed -E 's/^fluxnet-(.+)-(linux|macos)-[^-]+$/\1/')
got=$(fluxnet/bin/fluxnet version)
echo "$got"
[ "$got" = "fluxnet $want" ] || { echo "expected 'fluxnet $want'" >&2; exit 1; }

echo "==> runtime: the NIF and crypto load (no station started)"
out=$(env -u FLUXNET_CONFIG fluxnet/bin/fluxnet eval \
  'IO.puts(FluxNative.crc16_x25("123456789")); IO.puts(byte_size(:crypto.strong_rand_bytes(4)))')
echo "$out"
echo "$out" | grep -qx "36974" || { echo "flux_native NIF: no or wrong CRC" >&2; exit 1; }
echo "$out" | grep -qx "4" || { echo "crypto did not load" >&2; exit 1; }

echo "==> self-contained: no library from a package manager"
if [ "$(uname -s)" = Darwin ]; then
  bad=$(find fluxnet -type f \( -name '*.so' -o -name 'beam.smp' -o -name '*.dylib' \) \
          -exec otool -L {} \; | grep -E '^\s+(/opt/homebrew|/usr/local)/' || true)
  [ -z "$bad" ] || { echo "links outside the bundle:"; echo "$bad"; exit 1; } >&2
else
  # Linux: the runtime uses the system's libc and OpenSSL; list what it needs
  find fluxnet -type f -name '*.so' -path '*crypto*' -exec ldd {} \; | grep -E 'ssl|crypto' || true
fi

echo "==> files"
need="start stop console station.toml README.txt VERSION THIRD-PARTY-NOTICES.md
      flux_rawfd flux_as296 flux_tun flux_pty"
[ "$(uname -s)" = Darwin ] && need="$need flux_tun_helper"
for f in $need; do test -e "$f" || { echo "missing: $f" >&2; exit 1; }; done
for f in start stop console flux_rawfd flux_as296 flux_tun flux_pty; do
  test -x "$f" || { echo "not executable: $f" >&2; exit 1; }
done
ls service/ | grep -Eq '\.(service|plist)$' || { echo "no service unit" >&2; exit 1; }
if ls | grep -Eiq '\.(exe|dll|bat)$'; then echo "Windows parts in the bundle" >&2; exit 1; fi

# the pty sidecar runs (usage, exit 2) on this OS
set +e; ./flux_pty >/dev/null 2>&1; rc=$?; set -e
[ "$rc" = 2 ] || { echo "flux_pty did not run (exit $rc)" >&2; exit 1; }

echo "==> ok: $(cat VERSION)"
