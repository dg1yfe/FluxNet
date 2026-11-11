#!/usr/bin/env bash
# Clean-room guard (ADR-0012 / FD-6): FluxNet's tree holds only original work and
# public-protocol facts — no reverse-engineering artifacts of the original
# FlexNet/32 binaries, and no references to the separate analysis project.
#
# Fails if a tracked text file contains:
#   * decompiler labels:          FUN_xxxxxx, DAT_xxxxxx, LAB_xxxxxx, PTR_..._xxxxxx
#   * code/data addresses of the original images: 0x100xxxxx, 0x0040xxxx, 0x40xxxx
#   * generic shapes of names an analyst gives internal routines (*_impl, drv_*, g_*);
#     the specific names are in the external denylist (below), not in this repo
#   * internal (non-interface) struct offsets: "QSO+0x..", "QSO[6]", "LCB+.."
#   * references to the analysis project: its doc names (api-flxapi32*, l2-engine.md,
#     channel-*.md, …), qemu/test-reports, "analysis repo/commit/project",
#     work/unpacked, its crew names, and RE vocabulary (Ghidra, decompile,
#     disassembly, capstone, "reverse-engineered", "reversed from …", "image base").
#
# Interface facts stay allowed: opcode numbers, field offsets of the records
# applications exchange (the FRAME descriptor, monitor records, …), protocol
# constants. Genuine false positives go in scripts/clean-room-allowlist.txt
# (format and rules in that file).
#
# Optionally also an external denylist of identifiers that must not appear
# (one per line, '#' comments; matched case-sensitively as whole words). The
# list is kept outside this repository; without one the guard runs as above.
#
# Usage: scripts/check-clean-room.sh [--denylist <file>]   (from anywhere inside the repo)
#        CLEAN_ROOM_DENYLIST=<file> scripts/check-clean-room.sh
set -euo pipefail
deny=${CLEAN_ROOM_DENYLIST:-}
while [ $# -gt 0 ]; do
  case "$1" in
    --denylist) deny=${2:?--denylist needs a file}; shift 2 ;;
    *) echo "usage: $0 [--denylist <file>]" >&2; exit 2 ;;
  esac
done
if [ -n "$deny" ]; then
  [ -f "$deny" ] || { echo "clean-room: denylist $deny not found" >&2; exit 2; }
  deny=$(cd "$(dirname "$deny")" && pwd)/$(basename "$deny")
fi
cd "$(git rev-parse --show-toplevel)"
allow=scripts/clean-room-allowlist.txt

B='(^|[^0-9A-Za-z_])'   # left boundary (portable ERE, no \b)
E='([^0-9A-Fa-f]|$)'    # right boundary after a hex run
patterns=(
  'FUN_[0-9a-fA-F]{6}'
  'DAT_[0-9a-fA-F]{6}'
  'LAB_[0-9a-fA-F]{6}'
  'PTR_[A-Za-z_]*[0-9a-fA-F]{6}'
  "${B}0x100[0-9a-fA-F]{5}${E}"
  "${B}0x0040[0-9a-fA-F]{4}${E}"
  "${B}0x40[0-9a-fA-F]{4}${E}"
  '[a-z0-9]+_impl([^A-Za-z0-9_]|$)'
  "${B}drv_[a-z_]+"
  "${B}g_[a-z][A-Za-z0-9_]+"
  '(QSO|LCB) ?(\+ ?|\[)(0x[0-9a-fA-F]+|[0-9]+)'
  'api-flxapi32|api-conformance|api-commands|l2-engine|core-flexnet-dll|gateway-ipc|data-formats|router-axr|hw-as296|driver-linux-as296'
  'channel-(as296|6pack|kiss|axip|axudp|ipx|pr430|ether32|driver-abi)|gui-[a-z0-9]+\.md|app-[a-z0-9]+\.md|node-(router|session)'
  'qemu/test-reports|test-reports/|work/unpacked|doc/data/'
  'analysis (repo|commit|project|docs?)([^A-Za-z]|$)|flexnet32 analysis'
  "${B}(Spock|Chekov|Sulu|Uhura|Scotty)([^A-Za-z]|$)"
  '[Gg]hidra|[Dd]ecompil|[Dd]isassembl|capstone|image base'
  # "reversed" in the RE sense; an AX.25 "reversed path" is protocol and passes
  '[Rr]eversed ([A-Za-z`._-]+ )?(from|FlexNet|kernel|binar|driver|DLL|dll|code|internals|LCB|l2_|auto-router|routine|as296)'
  '[Rr]everse[- ]?engineered|[Rr]everse[- ]engineering'
)

# The allowlist: "path<TAB>fixed text" — a hit is excused when the line in that
# file contains the text. "path<TAB>*" excuses the whole file.
excused() { # excused <path> <line>
  [ -f "$allow" ] || return 1
  local p t
  while IFS=$'\t' read -r p t; do
    case "$p" in ''|'#'*) continue ;; esac
    [ "$p" = "$1" ] || continue
    [ "$t" = "*" ] && return 0
    [[ "$2" == *"$t"* ]] && return 0
  done <"$allow"
  return 1
}

fail=0
for pat in "${patterns[@]}"; do
  while IFS= read -r hit; do
    file=${hit%%:*}; rest=${hit#*:}; line=${rest#*:}
    [ "$file" = "$allow" ] && continue
    [ "$file" = scripts/check-clean-room.sh ] && continue
    excused "$file" "$line" && continue
    echo "clean-room: $file:${rest%%:*}: $line" | cut -c1-220
    fail=1
  done < <(git grep -I -n -E -e "$pat" || true)
done

# The external denylist: whole-word, case-sensitive, over the same files.
if [ -n "$deny" ]; then
  words=$(mktemp)
  trap 'rm -f "$words"' EXIT
  sed -e 's/#.*//' -e 's/[[:space:]]//g' "$deny" | grep -v '^$' >"$words" || true
  if [ -s "$words" ]; then
    while IFS= read -r hit; do
      file=${hit%%:*}; rest=${hit#*:}; line=${rest#*:}
      [ "$file" = "$allow" ] && continue
      excused "$file" "$line" && continue
      echo "clean-room (denylist): $file:${rest%%:*}: $line" | cut -c1-220
      fail=1
    done < <(git grep -I -n -w -F -f "$words" || true)
  fi
  echo "clean-room: denylist $(wc -l <"$words" | tr -d ' ') identifiers checked"
fi

if [ $fail -ne 0 ]; then
  echo "clean-room: FAILED (see scripts/check-clean-room.sh; false positives go in $allow)" >&2
  exit 1
fi
echo "clean-room: OK"
