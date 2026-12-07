#!/usr/bin/env bash
# Omanotch's install builds notchcast from a scratch folder: every local
# header notchcast.c includes must go there with it (3.6.0 and 3.6.1 left
# notchqueue.h out, so notchcast did not build on a new install), offline.
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
N=$R/src/omanotch/guest/notchcast
I=$R/src/omanotch/guest/install.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
line=$(grep -E '^cp "\$here/notchcast/notchcast\.c"' "$I") || { echo "FAIL no cp line for notchcast in install.sh"; exit 1; }
here=$R/src/omanotch/guest build=$T
eval "$line" || { echo "FAIL the cp line failed: $line"; exit 1; }
fails=0
for h in $(sed -n 's/^#include "\([^"]*\)".*/\1/p' "$N/notchcast.c"); do
  [[ $h == *-client-protocol.h ]] && continue   # made by build.sh from wayland-protocols
  if [[ -f $T/$h ]]; then echo "ok   $h goes with it"; else echo "FAIL $h is not copied"; fails=$((fails + 1)); fi
done
[[ -f $T/build.sh ]] && echo "ok   build.sh goes with it" || { echo "FAIL build.sh"; fails=$((fails + 1)); }
(( fails == 0 )) && echo "omanotch-build-files: all ok" || exit 1
