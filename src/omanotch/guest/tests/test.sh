#!/bin/bash
# Offline tests of Omanotch's VM side (no Wayland, no Hyprland needed).
set -euo pipefail
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cc -std=c11 -Wall -Wextra -Werror -I../notchcast -o "$out/notch-place-test" notch-place-test.c
"$out/notch-place-test"
cc -std=c11 -Wall -Wextra -Werror -I../notchcast -o "$out/test_notchrule" test_notchrule.c -lm
"$out/test_notchrule"
cc -std=c11 -Wall -Wextra -Werror -I../notchcast -o "$out/test_notchqueue" test_notchqueue.c
"$out/test_notchqueue"
python3 test_bar_patch.py
python3 test_copies.py
bash start-limit.sh
bash fullpanel-skip.sh
# install.sh copies every local header in notchcast/ into its build folder (#876).
cp_line=$(sed -n '/^cp "\$here\/notchcast\/notchcast\.c"/ { p; q; }' ../install.sh)
[[ -n $cp_line ]] || { echo "FAIL install.sh: missing notchcast cp line"; exit 1; }
mkdir -p "$out/build"
here=$(cd .. && pwd) build="$out/build" /bin/bash -eu -c "$cp_line"
for f in ../notchcast/*.h; do
  h=$(basename "$f")
  [[ -f $out/build/$h ]] || { echo "FAIL install.sh did not copy $h"; exit 1; }
done
echo "ok   install.sh copies every notchcast header"
