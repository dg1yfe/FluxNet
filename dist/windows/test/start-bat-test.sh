#!/usr/bin/env bash
# Test where start.bat puts the station's data (FLUXNET_DATA), with a stand-in
# for the release that writes down what it was given. Needs wine; a folder is
# made read-only with chmod, as the install folder is for a user.
#   usage: dist/windows/test/start-bat-test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
cleanup() {
  chmod -R u+w "$work"
  wineserver -k 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

export WINEPREFIX="$work/prefix" WINEDEBUG=-all
wineboot -i >/dev/null 2>&1
winpath() { winepath -w "$1" 2>/dev/null; }

local_app_data="$work/local"
fail=0
# station <name>: a bundle in a folder named like an installed one
station() {
  local d="$work/$1/Program Files (x86)"
  mkdir -p "$d/fluxnet/bin"
  cp "$here/../../skel/windows/start.bat" "$d/"
  printf '@echo off\r\n>"%%~dp0..\\..\\..\\got.txt" echo %%FLUXNET_DATA%%\r\n' >"$d/fluxnet/bin/fluxnet.bat"
  echo "$d"
}
# run <dir> [FLUXNET_DATA]
run() {
  printf '@echo off\r\nset "LOCALAPPDATA=%s"\r\nset "FLUXNET_DATA=%s"\r\ncall "%s"\r\n' \
    "$(winpath "$local_app_data")" "${2:-}" "$(winpath "$1/start.bat")" >"$work/run.bat"
  wine cmd /c "$(winpath "$work/run.bat")" >/dev/null 2>&1 || true
}
# expect <name> <dir> <expected data folder, as Windows names it>
expect() {
  local got; got=$( { tr -d '\r' <"$2/../got.txt" | sed 's/ *$//'; } 2>/dev/null || echo "(the station was not started)")
  if [ "$(echo "$got" | tr 'A-Z' 'a-z')" = "$(echo "$3" | tr 'A-Z' 'a-z')" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: data in '$got', expected '$3'"; fail=1
  fi
}

user_data="$(winpath "$local_app_data")\\FluxNet\\data"

d=$(station new); run "$d"
expect "a folder we may write in: data next to start.bat" "$d" "$(winpath "$d")\\data"
[ -z "$(ls -A "$d/data")" ] || { echo "FAIL: left a file in data: $(ls -A "$d/data")"; fail=1; }

# as under Program Files: nothing may be created there
d=$(station installed); chmod a-w "$d"; run "$d"
expect "a folder we may not write in: the user's own data folder" "$d" "$user_data"
[ -d "$local_app_data/FluxNet/data" ] || { echo "FAIL: the user's data folder was not made"; fail=1; }

# as after a service install: data is there, but only for administrators
d=$(station service); mkdir "$d/data"; chmod a-w "$d/data"; run "$d"
expect "data we may not write in: the user's own data folder" "$d" "$user_data"

d=$(station named); chmod a-w "$d"; run "$d" 'C:\elsewhere'
expect "FLUXNET_DATA set: taken as it is" "$d" 'C:\elsewhere'

exit $fail
