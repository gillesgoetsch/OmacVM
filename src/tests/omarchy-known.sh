#!/usr/bin/env bash
# omacvm check's "Omarchy version" line (guest/check.sh's omarchy_newer and
# its one list, OMARCHY_KNOWN): an Omarchy newer than the newest known gets a
# warning (no block), offline.
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
C=$R/src/guest/check.sh
fails=0
eval "$(awk '/^# >>> omarchy-known/ {on = 1} on {print} /^# <<< omarchy-known/ {exit}' "$C")"
declare -F omarchy_newer >/dev/null || { echo "FAIL no omarchy_newer in check.sh"; exit 1; }
t() {  # want version
  local out; out=$(omarchy_newer "$2")
  if [[ $out == "$1" ]]; then echo "ok   '$2' -> '$out'"; else echo "FAIL '$2': want '$1', got '$out'"; fails=$((fails + 1)); fi
}
[[ ${OMARCHY_KNOWN##* } == 4.6 ]] && echo "ok   the newest known is 4.6" || { echo "FAIL newest known: $OMARCHY_KNOWN"; fails=$((fails + 1)); }
t "" 4.6.0-1
t "" 4.6.1-1   # 4.6.1 (2026-12-10): a patch release, no warning
t "" 4.6.3-2
t "" 4.5.0-3
t "" 4.0.1
t 4.6 4.7.0-1
t 4.6 5.0.0
t 4.6 4.10.0
t 4.6 4.08.0
t "" ""
t "" not-a-version
OMARCHY_KNOWN="4.5 4.10"
t "" 4.10.2
t 4.10 4.11.0
t "" 4.9.0
# The line is a warning: never a FAIL.
grep -A3 '^om_k=$(omarchy_newer' "$C" | grep -q '^  warn "Omarchy version"' && echo "ok   a warning (no block)" || { echo "FAIL not a warn line"; fails=$((fails + 1)); }
(( fails == 0 )) && echo "omarchy-known: all ok" || { echo "omarchy-known: $fails failed"; exit 1; }
