#!/usr/bin/env bash
# Test the installer's station.toml edits (flexapi-toml.nsh): FindFlexapi and
# FlexapiProfileToNt. Builds a tiny NSIS exe and runs it on one station.toml per
# case. Needs makensis; on non-Windows hosts also wine.
#   usage: dist/windows/test/flexapi-toml-test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
makensis -V1 "-DOUTFILE=$work/t.exe" "$here/flexapi-toml-test.nsi" >/dev/null
run() { if [ "${OS:-}" = Windows_NT ]; then "$1"; else wine "$1" 2>/dev/null; fi; }

fail=0
# case <name> <expected found> <input> <expected output>   (\n line ends; CRLF is
# added to the input, and CRLF is stripped before comparing)
case_() {
  local name=$1 want_found=$2 input=$3 want=$4 d="$work/$1"
  mkdir -p "$d"; cp "$work/t.exe" "$d/"
  printf '%b' "$input" | sed 's/$/\r/' >"$d/station.toml"
  run "$d/t.exe"
  local got found
  got=$(tr -d '\r' <"$d/station.toml"); found=$(cat "$d/found.txt")
  if [ "$got" != "$(printf '%b' "$want")" ] || [ "$found" != "$want_found" ]; then
    echo "FAIL $name"; echo "--- want (found=$want_found)"; printf '%b\n' "$want"
    echo "--- got (found=$found)"; echo "$got"; fail=1
  else
    echo "ok   $name"
  fi
  [ -z "$(ls "$d" | grep -v -e t.exe -e station.toml -e found.txt)" ] || { echo "FAIL $name: temp file left"; fail=1; }
}

case_ legacy-to-nt found \
  'mycall = "N0CALL"\n[flexapi]\nexecutable = "x"\nprofile = "legacy"\n[node]\ncall = "N0"' \
  'mycall = "N0CALL"\n[flexapi]\nexecutable = "x"\nprofile = "nt"\n[node]\ncall = "N0"'
case_ already-nt found \
  '[flexapi]\nprofile = "nt"' \
  '[flexapi]\nprofile = "nt"'
case_ already-nt-single-quotes found \
  "[flexapi]\n  profile='nt'   # set by hand" \
  "[flexapi]\n  profile='nt'   # set by hand"
case_ indented-with-comment found \
  "[flexapi]\n\tprofile = 'legacy'  # desktop" \
  '[flexapi]\nprofile = "nt"'
case_ no-profile-then-table found \
  '[flexapi]\nexecutable = "x"\n[timing]\nt1 = 3000' \
  '[flexapi]\nexecutable = "x"\nprofile = "nt"\n[timing]\nt1 = 3000'
case_ no-profile-at-end found \
  'mycall = "A"\n[flexapi]\nexecutable = "x"' \
  'mycall = "A"\n[flexapi]\nexecutable = "x"\nprofile = "nt"'
case_ no-profile-at-end-with-newline found \
  'mycall = "A"\n[flexapi]\nexecutable = "x"\n' \
  'mycall = "A"\n[flexapi]\nexecutable = "x"\nprofile = "nt"'
case_ profiles-is-not-profile found \
  '[flexapi]\nprofiles = 1\n[x]' \
  '[flexapi]\nprofiles = 1\nprofile = "nt"\n[x]'
case_ no-flexapi "" \
  'mycall = "A"\n[other]\nprofile = "legacy"\n# [flexapi]' \
  'mycall = "A"\n[other]\nprofile = "legacy"\n# [flexapi]'

exit $fail
