#!/usr/bin/env bash
# Check that nothing which runs with administrator rights (or as LocalSystem) is
# started by a bare name. Windows would look for it next to the calling program
# and in the current folder first, where anyone may have put a file of that
# name. The system's programs are named by the system folder, asked of Windows
# itself and not of an environment variable.
#
# Usage: check-elevated-paths.sh   (from anywhere)
# Exit 0 if so, 1 with the lines that are not.
set -uo pipefail
cd "$(dirname "$0")/../.."
bad=0
report() { # report <what> <matching lines>
  [ -z "$2" ] && return 0
  echo "check-elevated-paths: $1:" >&2
  printf '%s\n' "$2" | sed 's/^/  /' >&2
  bad=1
}
nsi=dist/windows/fluxnet.nsi

# every command the installer runs begins with a path: "$SYSDIR\... or "$R9"
report "the installer runs a program by name" \
  "$(grep -nE '^[[:space:]]*(nsExec::Exec(ToLog|ToStack)?|Exec|ExecWait)[[:space:]]' $nsi |
    grep -vE "(Exec(ToLog|ToStack|Wait)?)[[:space:]]+[\`']\"\\$")"
# opening a file by its type would do so with the installer's rights
report "the installer opens a file with whatever is registered for it" \
  "$(grep -nE 'MUI_FINISHPAGE_SHOWREADME[[:space:]]+"[^"]|^[[:space:]]*ExecShell' $nsi)"
report "the tray launcher names a program without its folder" \
  "$(grep -nE 'Command::new\("|w\("[^"\\]*\.exe"\)' sidecar/flux_launcher/src/*.rs)"
report "a sidecar finds the system folder through the environment" \
  "$(grep -nE 'var(_os)?\("(SystemRoot|windir|ComSpec)"\)' sidecar/*/src/*.rs)"
report "the station runs a program by name" \
  "$(grep -nE 'System\.cmd\([[:space:]]*"|^[[:space:]]*"eventcreate",' apps/*/lib/flux_core/start_error.ex)"

[ "$bad" = 0 ] && echo "check-elevated-paths: OK"
exit "$bad"
