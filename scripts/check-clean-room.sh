#!/usr/bin/env bash
# Clean-room guard (ADR-0012 / FD-6): FluxNet's tree holds only original work and
# public-protocol facts — no reverse-engineering artifacts of the original
# FlexNet/32 binaries, and no references to the separate analysis project.
#
# Fails if a tracked text file contains:
#   * decompiler labels:          FUN_xxxxxx, DAT_xxxxxx, LAB_xxxxxx, PTR_..._xxxxxx
#   * code/data addresses of the original images: 0x100xxxxx, 0x0040xxxx, 0x40xxxx
#   * names an analyst gave to internal routines (ca_tick, l2_timer_tick, *_impl, …)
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
# Usage: scripts/check-clean-room.sh      (from anywhere inside the repo)
set -euo pipefail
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
  'ca_(tx_permitted|backoff|tick|on_rx_frame|set_station_load|send_or_queue|init_port|init_all_ports|load_txdelays|set_ptt_mode|burst_load)'
  'l2_(timer_tick|init_qso_core|link_release|heard_station_add|rx_frame_dispatch|rx_frame_core|port_set_mode|refuse_dama_master|port_turn)'
  '[a-z0-9]+_impl([^A-Za-z0-9_]|$)'
  'ax25_rx_parse|kernel_main_loop|api_server_thread|api_client_free_by_pid|api_ipc_init|channel_state_poll|per_loop_service|rmnc_crc_update'
  "${B}drv_[a-z_]+"
  'sixpack_(tx_commit|rx_parse|init_channel|emit_byte)|kiss_(tx_frame|emit_byte|rx_poll)'
  'as296_(reader_thread|send_config_report|find_and_open|kiss_rx_parse|kiss_put_escaped|close_device|load_hid_dll|save_registry|dlgproc|record_error|msgbox_error)'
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

if [ $fail -ne 0 ]; then
  echo "clean-room: FAILED (see scripts/check-clean-room.sh; false positives go in $allow)" >&2
  exit 1
fi
echo "clean-room: OK"
