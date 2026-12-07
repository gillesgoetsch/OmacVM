#!/usr/bin/env bash
# omacvm check's "Omarchy version" line: a VM on an Omarchy newer than the
# newest one in guest/omarchy-versions gets a warning (no block), offline.
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
K=$R/src/guest/omarchy-known.sh
fails=0
t() {  # want-rc want-out version [list]
  local out rc
  out=$(bash "$K" "$3" ${4:+"$4"}); rc=$?
  if [[ "$rc $out" == "$1 $2" ]]; then echo "ok   $3 ${4:+($4) }-> $rc $out"
  else echo "FAIL $3: want '$1 $2', got '$rc $out'"; fails=$((fails + 1)); fi
}
newest=$(grep -E '^[0-9]+\.[0-9]+$' "$R/src/guest/omarchy-versions" | tail -n 1)
[[ $newest == 4.6 ]] && echo "ok   the newest known is 4.6" || { echo "FAIL newest known: $newest"; fails=$((fails + 1)); }
t 0 "" 4.6.0-1
t 0 "" 4.6.3-2
t 0 "" 4.5.0-3
t 0 "" 4.0.1
t 1 4.6 4.7.0-1
t 1 4.6 5.0.0
t 1 4.6 4.10.0
t 2 "" ""
t 2 "" "not-a-version"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf '# c\n4.5\n4.6\n4.10\n' > "$T/list"
t 0 "" 4.10.2 "$T/list"
t 1 4.10 4.11.0 "$T/list"
t 2 "" 4.6.0 "$T/none"
# check.sh reads the list through this helper and warns, never fails.
grep -q 'omarchy-known.sh' "$R/src/guest/check.sh" && echo "ok   check.sh asks omarchy-known.sh" || { echo "FAIL check.sh does not ask"; fails=$((fails + 1)); }
line=$(grep -n 'omarchy-known.sh' "$R/src/guest/check.sh" | head -1 | cut -d: -f1)
sed -n "$line,$((line + 3))p" "$R/src/guest/check.sh" | grep -q 'warn "Omarchy version"' && echo "ok   a warning (no block)" || { echo "FAIL not a warn line"; fails=$((fails + 1)); }
(( fails == 0 )) && echo "omarchy-known: all ok" || { echo "omarchy-known: $fails failed"; exit 1; }
