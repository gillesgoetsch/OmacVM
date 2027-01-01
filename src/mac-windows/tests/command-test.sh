#!/bin/bash
# omacvm-mac with stand-ins for ssh, the window, Hyprland and Omarchy's menu. The
# stand-in ssh runs what it gets in a home folder of its own, as the Mac would.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(mktemp -d)
trap 'rm -rf -- "${t:?}"' EXIT
mkdir -p "$t"/{bin,home,mac,share/mac,share/guest}
export HOME=$t/home XDG_CONFIG_HOME=$t/home/.config XDG_STATE_HOME=$t/home/.state PATH=$t/bin:$PATH T=$t
export OMACVM_MAC_WINDOWS=$t/share OMACVM_MAC_WINDOW=$t/bin/window
M=$here/../guest/omacvm-mac

stub() { { echo '#!/bin/bash'; cat; } >"$1"; chmod +x "$1"; }
stub "$t/bin/ssh" <<'EOF'
while [[ $1 != -- ]]; do echo "$1" >>"$T/ssh-options"; shift; done
if [[ $2 == stranger ]]; then echo "user@stranger: Permission denied (publickey)." >&2; exit 255; fi
cd "$T/mac" && exec /bin/bash -c "$3"
EOF
stub "$t/bin/xcode-select" <<<'[[ ! -e $T/no-xcode ]] || { echo "xcode-select: error: no developer tools" >&2; exit 2; }'
stub "$t/bin/xcrun" <<<'cat "$T/devices"'
stub "$t/share/mac/serve" <<<''
stub "$t/share/guest/install.sh" <<<'echo "ok all of it"'
stub "$t/bin/window" <<<'printf "%s|" "$@" >"$T/opened"'
stub "$t/bin/systemd-cat" <<<'shift 2; exec "$@"'
stub "$t/bin/hyprctl" <<<'echo "[{\"focused\": true, \"width\": 3000, \"height\": 2000, \"scale\": 2}]"'
stub "$t/bin/omarchy-menu-select" <<<'printf "%s\n" "$@" >"$T/menu"; [[ -s $T/pick ]] && cat "$T/pick"'
stub "$t/bin/omarchy-menu-input" <<<'echo macmini'
stub "$t/bin/omarchy-notification-send" <<<'echo "${*: -1}" >"$T/note"'
cat >"$t/devices" <<'EOF'
{ "devices": {
  "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
    { "udid": "OLD-1", "name": "iPhone 17", "state": "Shutdown", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17" } ],
  "com.apple.CoreSimulator.SimRuntime.iOS-27-3": [
    { "udid": "AAAA-1", "name": "iPhone 17", "state": "Booted", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17" },
    { "udid": "BBBB-2", "name": "iPhone 17", "state": "Shutdown", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17" },
    { "udid": "CCCC-3", "name": "Dave's iPad; $(touch /tmp/no)", "state": "Shutdown", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPad-mini" } ],
  "com.apple.CoreSimulator.SimRuntime.tvOS-27-3": [
    { "udid": "TV-1", "name": "Apple TV", "state": "Shutdown", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.Apple-TV" } ] } }
EOF

fail=0
expect() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: wanted [$2], got [$3]"; fail=1; fi; }
# What the person reads when the launcher started it, as here it has no terminal.
says() { rm -f "$t/note"; "$M" "$@" >/dev/null 2>&1 || true; cat "$t/note" 2>/dev/null || true; }
# What the window gets, at most the first $1 words.
opened() { for _ in {1..50}; do [[ ! -s $t/opened ]] || break; sleep 0.05; done; cat "$t/opened" 2>/dev/null || echo none; rm -f "$t/opened"; }

expect "no Mac: says how to name one" "Name a Mac with Xcode first: omacvm-mac use HOST" "$(says open simulator)"
expect "a login that fails: what ssh said, and what to try" \
  "stranger did not answer as it should. user@stranger: Permission denied (publickey). Check that this works in a terminal: ssh stranger" "$(says use stranger)"
touch "$t/no-xcode"
expect "a Mac without Xcode" "macmini did not answer as it should. xcode-select: error: no developer tools Check that this works in a terminal: ssh macmini" "$(says use macmini)"
rm "$t/no-xcode"
expect "neither is kept" "" "$(ls "$XDG_CONFIG_HOME/omacvm" 2>/dev/null)"
expect "a Mac that answers is" "Simulators come from macmini now. macmini" "$(says use macmini) $(cat "$XDG_CONFIG_HOME/omacvm/mac-windows")"
expect "and has the helper's source" serve "$(ls "$t"/mac/Library/Caches/org.omacvm.mac-windows/*)"
expect "ssh never asks for anything" 1 "$(sort -u "$t/ssh-options" | grep -c BatchMode=yes)"

expect "the list: the newest system first, and what tells twins apart" "iPhone 17 iOS 27.3, running, AAAA
iPhone 17 iOS 27.3, BBBB
Dave's iPad; \$(touch /tmp/no) iOS 27.3
iPhone 17 iOS 26.4" "$("$M" simulators | tr -s ' ')"

"$M" open simulator iphone 17
expect "open: title, room on the screen and the way to the Mac" "iPhone 17|1350x900|ssh|-T|" "$(opened | cut -d'|' -f1-4)|"
"$M" open simulator "dave's iPad; \$(touch /tmp/no)"
folder=$(cd "$t/mac" && echo Library/Caches/org.omacvm.mac-windows/*)
expect "a name is only a name" "Dave's iPad; \$(touch /tmp/no) /bin/bash $folder/serve CCCC-3" "$(opened | awk -F'|' '{ print $1, $(NF - 1) }')"
"$M" open simulator
expect "without a name: the last one" "/bin/bash $folder/serve CCCC-3" "$(opened | awk -F'|' '{ print $(NF - 1) }')"
expect "a name that isn't there" "macmini has no such simulator. This lists them: omacvm-mac simulators" "$(says open simulator "iPhone 3G")"

"$M" choose simulator
expect "nothing chosen: no window" none "$(opened)"
rm -r "$XDG_CONFIG_HOME/omacvm"; printf 'iPhone 17\tiOS 27.3, BBBB' >"$t/pick"
"$M" choose simulator
expect "from the launcher without a Mac: asks for it, then opens" "macmini|/bin/bash $folder/serve BBBB-2" "$(opened | awk -F'|' '{ print $(NF - 2) "|" $(NF - 1) }')"
stub "$t/share/guest/install.sh" <<<'echo "needed the window was built for other libraries"'
expect "a window that no longer starts: says so" "iPhone simulators: the window was built for other libraries" "$(says open simulator)"
exit $fail
