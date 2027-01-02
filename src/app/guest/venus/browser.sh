#!/bin/bash
# browser.sh (as root, in an OmacVM.app VM): Chrome, Chromium and Brave draw with
# Vulkan, the feature browser-vulkan (ADR 0084). ANGLE, the OpenGL these browsers use,
# then runs on Vulkan (Venus) instead of the VM's OpenGL (virgl).
#   browser.sh on|off     set it up or take it out (guest/install.sh's browser-vulkan step)
#   browser.sh            at each start, before the desktop (omacvm-browser-vulkan.service)
#   browser.sh --status   one line: STATE DETAIL, STATE one of ok | off | needed
# It is one line in each browser's own flags file, always the same, so it can be found
# and removed again. A browser with ANGLE switches of the user's stays as it is. The line
# is there only when the Mac's app shares OpenGL pictures with Vulkan at this start
# (OMACVM_VKBROWSER=1 in host.env) and the VM has a Venus driver: without them the
# browsers would draw on the CPU.
# Tests: src/tests/browser-vulkan.sh (offline).
set -euo pipefail
cd "$(dirname "$0")"
ENV=${OMACVM_ENV:-/etc/omacvm/env}
HOST=${OMACVM_HOST_ENV:-/run/omacvm/host.env}
UNIT=omacvm-browser-vulkan.service
UNITS=${OMACVM_UNITS:-/etc/systemd/system}
ETC=${OMACVM_ETC:-/etc}
# Without the second switch ANGLE turns primitive restart on for every indexed draw.
# Metal has it for strips only, so KosmicKrisp rewrites each draw's indices in a compute
# pass: WebGL Aquarium at 2 fps until the browser's GPU process ends.
LINE="--use-angle=vulkan --disable-angle-features=supportsPrimitiveTopologyListRestart"

val() { sed -n "s/^$1=//p" "$ENV" 2>/dev/null | tail -1; }
action=${1:-start}
U=$(val OMACVM_USER)
[[ -n $U ]] || { echo "browser.sh: no OMACVM_USER in $ENV" >&2; exit 1; }
H=${OMACVM_HOME:-$(getent passwd "$U" | cut -d: -f6)}
# shellcheck disable=SC1091
source ../../../guest/home-files.sh   # the home is written as the user

installed() {   # BROWSER
  [[ $1 != chrome ]] || set -- google-chrome-stable
  command -v "$1" >/dev/null
}
own_angle() {   # BROWSER FLAGS: switches of the user's, there or in /etc (browsers read both)
  grep -qE '^[^#]*--(use-angle|disable-angle-features)=' <<<"$2"$'\n'"$(cat "$ETC/$1-flags.conf" 2>/dev/null || true)"
}
why_not() {   # why the browsers stay on OpenGL at this start; nothing: Vulkan
  if ! grep -qx 'OMACVM_VKBROWSER=1' "$HOST" 2>/dev/null; then echo "the app shares no pictures with Vulkan at this start"
  elif ! ./vulkan-virtio.sh --ready; then echo "no Venus driver in the VM yet"; fi
}

set_lines() {   # on|off: our line in each browser's flags file, or not
  local b f have new
  for b in chrome chromium brave; do
    f=$H/.config/$b-flags.conf
    have=$(home_cat "$f" || true)
    new=$(grep -vxF -- "$LINE" <<<"$have" || true)
    if [[ $1 == on ]] && installed "$b" && ! own_angle "$b" "$new"; then new+=${new:+$'\n'}$LINE; fi
    [[ $new != "$have" ]] || continue
    home_mkdir "$H/.config"
    printf '%s\n' "$new" | home_write "$f"
  done
}

status() {
  local b have why with=""
  [[ $(val OMACVM_FEATURE_browser_vulkan) != off ]] || { echo off; return; }
  why=$(why_not)
  [[ -z $why ]] || { echo "off $why"; return; }
  for b in chrome chromium brave; do
    installed "$b" || continue
    have=$(home_cat "$H/.config/$b-flags.conf" || true)
    if grep -qxF -- "$LINE" <<<"$have"; then with+="${with:+, }$b"
    elif ! own_angle "$b" "$have"; then echo "needed $b lacks its switches"; return; fi
  done
  echo "ok $with"
}

case $action in
  on)
    install -Dm644 "$UNIT" "$UNITS/$UNIT"
    systemctl enable "$UNIT" >/dev/null 2>&1 || true ;;
  off)
    [[ ! -e $UNITS/$UNIT ]] || systemctl disable "$UNIT" >/dev/null 2>&1 || true
    rm -f "$UNITS/$UNIT"
    set_lines off; exit 0 ;;
  start) ;;
  --status) status; exit 0 ;;
  *) echo "usage: browser.sh [on|off|--status]" >&2; exit 2 ;;
esac
if [[ -z $(why_not) ]]; then set_lines on; else set_lines off; fi
