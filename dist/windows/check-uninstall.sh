#!/usr/bin/env bash
# Check that the NSIS uninstaller removes everything the installer lays down.
#
# SEC_CORE installs the staged bundle wholesale (File /r "${SRCDIR}\*"), while
# the Uninstall section deletes by name. So every top-level entry of the bundle
# needs a matching `Delete "$INSTDIR\<name>"` (file) or `RMDir /r "$INSTDIR\<name>"`
# (directory) in the Uninstall section. Kept on purpose: station.toml (the
# user's config; data\ is not in the bundle). The files the installer itself
# writes (station.toml.example, uninstall.exe) are checked too.
#
# Usage: check-uninstall.sh <staged-bundle-dir> [fluxnet.nsi]
# Exit 0 if complete, 1 with the missing names otherwise.
set -euo pipefail

bundle=${1:?usage: check-uninstall.sh <staged-bundle-dir> [fluxnet.nsi]}
nsi=${2:-$(dirname "$0")/fluxnet.nsi}
keep="station.toml"
extra_files="station.toml.example uninstall.exe"

[ -d "$bundle" ] || { echo "check-uninstall: no such bundle dir: $bundle" >&2; exit 2; }
[ -f "$nsi" ] || { echo "check-uninstall: no such script: $nsi" >&2; exit 2; }

# The Uninstall section only (from `Section "Uninstall"` to its SectionEnd),
# CRLF-tolerant.
section=$(tr -d '\r' <"$nsi" | awk '/^Section "Uninstall"/{on=1} on{print} on&&/^SectionEnd/{exit}')
[ -n "$section" ] || { echo "check-uninstall: no Uninstall section in $nsi" >&2; exit 2; }

removes() { # removes <kind> <name>: does the section remove $INSTDIR\<name>?
  local pat
  if [ "$1" = dir ]; then pat='RMDir /r "$INSTDIR\'"$2"'"'; else pat='Delete "$INSTDIR\'"$2"'"'; fi
  grep -qiF -- "$pat" <<<"$section"
}

# The firewall rules it removes are those of the release's own programs: a
# match on the whole folder could take rules of programs that are not ours.
if ! grep -qF -- "-like '\$INSTDIR\\fluxnet\\*'" <<<"$(grep -F 'NetFirewallApplicationFilter' <<<"$section")"; then
  echo "check-uninstall: the firewall rules are not matched as \$INSTDIR\\fluxnet\\*" >&2
  exit 1
fi

missing=()
n=0
for path in "$bundle"/* "$bundle"/.[!.]*; do
  [ -e "$path" ] || continue
  name=$(basename "$path")
  [ "$name" = "$keep" ] && continue
  if [ -d "$path" ]; then kind=dir; else kind=file; fi
  removes "$kind" "$name" || { missing+=("$name ($kind)"); n=$((n + 1)); }
done
for name in $extra_files; do
  removes file "$name" || { missing+=("$name (file, written by the installer)"); n=$((n + 1)); }
done

if [ "$n" -gt 0 ]; then
  echo "check-uninstall: the Uninstall section of $nsi does not remove:" >&2
  printf '  %s\n' "${missing[@]}" >&2
  exit 1
fi
echo "check-uninstall: OK, every top-level bundle entry is removed (kept: $keep)"
