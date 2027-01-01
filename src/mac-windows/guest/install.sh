#!/bin/bash
# iPhone simulators (feature mac-windows, docs/mac-windows.md), as root in the VM:
#   install.sh on         builds the window (C, against the VM's own libraries) when
#                         it is missing, older or no longer starts, and puts in the
#                         command omacvm-mac and the app launcher's entry
#   install.sh off        closes open windows and takes all of that away again (silent
#                         when nothing is there)
#   install.sh --status   one line: STATE DETAIL, STATE one of ok | off | needed
# Tests: src/mac-windows/tests/run.sh (OMACVM_MAC_WINDOWS_ROOT puts every path under
# a scratch folder).
set -euo pipefail
cd "$(dirname "$0")"
PKG_ADD=${OMACVM_PKG_ADD:-$PWD/../../guest/pkg-add}
ROOT=${OMACVM_MAC_WINDOWS_ROOT:-}
WINDOW=$ROOT/usr/local/lib/omacvm/omacvm-mac-window
COMMAND=$ROOT/usr/local/bin/omacvm-mac
ENTRY=$ROOT/usr/local/share/applications/omacvm-simulator.desktop

digest() { LC_ALL=C; cat ./*.c ./*.h build.sh | sha256sum | cut -c1-16; } # in a subshell, for the language
current() { [[ -x $WINDOW && $(cat "$WINDOW.build" 2>/dev/null) == "$(digest)" ]]; }
# FFmpeg gets another library name with each big version.
starts() { [[ $(ldd "$WINDOW" 2>&1) != *"not found"* ]]; }

case ${1:-} in
  --status)
    if [[ ! -x $WINDOW && ! -e $COMMAND ]]; then echo "off it is not set up"
    elif ! current; then echo "needed the window is missing or older than this OmacVM: omacvm apply"
    elif ! starts; then echo "needed the window was built for other libraries than the VM has now: omacvm apply"
    elif [[ ! -x $COMMAND || ! -f $ENTRY ]]; then echo "needed a part of it is missing: omacvm apply"
    else echo "ok window, command and launcher entry"; fi ;;
  on)
    if ! current || ! starts; then
      echo "iPhone simulators: building the window"
      "$PKG_ADD" ffmpeg jq openssh pango wayland-protocols wl-clipboard base-devel
      t=$(mktemp -d)
      trap 'rm -rf -- "${t:?}"' EXIT
      ./build.sh "$t" || { echo "iPhone simulators: the window did not build" >&2; exit 1; }
      install -Dm755 "$t/omacvm-mac-window" "$WINDOW"
      (digest) >"$WINDOW.build"
    fi
    install -Dm755 omacvm-mac "$COMMAND"
    install -Dm644 omacvm-simulator.desktop "$ENTRY" ;;
  off)
    if open=$(pidof "$WINDOW"); then kill $open; fi
    rm -f "$WINDOW" "$WINDOW.build" "$COMMAND" "$ENTRY" ;;
  *) echo "usage: install.sh on|off|--status" >&2; exit 2 ;;
esac
