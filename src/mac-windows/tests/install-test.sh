#!/bin/bash
# The VM step (guest/install.sh) with every path under a scratch folder.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(mktemp -d)
trap 'rm -rf -- "${t:?}"' EXIT
printf '#!/bin/bash\n' >"$t/pkg-add"; chmod +x "$t/pkg-add"
export OMACVM_MAC_WINDOWS_ROOT=$t/root OMACVM_PKG_ADD=$t/pkg-add
I=$here/../guest/install.sh
W=$t/root/usr/local/lib/omacvm/omacvm-mac-window
fail=0
expect() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: wanted [$2], got [$3]"; fail=1; fi; }
state() { "$I" --status | cut -d' ' -f1; }
expect "status before: off" off "$(state)"
"$I" on >"$t/out" 2>&1 || cat "$t/out"
expect "on: everything is there" ok "$(state)"
if command -v desktop-file-validate >/dev/null; then
  expect "the launcher's entry is valid" "" "$(desktop-file-validate "$t/root/usr/local/share/applications/omacvm-simulator.desktop" 2>&1)"
fi
touch -d 2000-01-01 "$W"; "$I" on >/dev/null
expect "on again: not built again" 2000 "$(date -r "$W" +%Y)"
echo 0000 >"$W.build"
expect "an older window: needed" needed "$(state)"
"$I" on >/dev/null
expect "and built again" ok "$(state)"
"$I" off
expect "off: nothing left" "off " "$(state) $(find "$t/root" ! -type d)"
expect "off again: silent" "" "$("$I" off 2>&1)"
exit $fail
