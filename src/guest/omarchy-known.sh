#!/bin/bash
# omarchy-known.sh VERSION [LIST]: is this Omarchy (pacman's version, e.g.
# 4.6.0-1) one this OmacVM knows? LIST is guest/omarchy-versions (beside this
# script): major.minor per line, the newest last. Exit 0 when VERSION's
# major.minor is not newer than the newest known; exit 1 and the newest known
# on stdout when it is; exit 2 when VERSION or LIST cannot be read.
# Test: src/tests/omarchy-known.sh
set -uo pipefail
v=${1:-}
list=${2:-$(dirname "$(readlink -f "$0")")/omarchy-versions}
[[ $v =~ ^([0-9]+)\.([0-9]+) ]] || exit 2
maj=${BASH_REMATCH[1]} min=${BASH_REMATCH[2]}
newest=$(grep -E '^[0-9]+\.[0-9]+$' "$list" 2>/dev/null | tail -n 1)
[[ $newest =~ ^([0-9]+)\.([0-9]+)$ ]] || exit 2
if (( 10#$maj > 10#${BASH_REMATCH[1]} || (10#$maj == 10#${BASH_REMATCH[1]} && 10#$min > 10#${BASH_REMATCH[2]}) )); then
  echo "$newest"
  exit 1
fi
exit 0
