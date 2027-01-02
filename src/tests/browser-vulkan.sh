#!/bin/bash
# Chrome, Chromium and Brave on Vulkan (src/app/guest/venus/browser.sh, ADR 0084) against
# stand-ins: a home, host.env, the browsers, pacman and systemctl. Offline.
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-browser-vulkan.XXXXXX")
trap 'rm -rf "$T"' EXIT
fail=0
expect() {   # WHAT WANT GOT
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: want '$2', got '$3'"; fail=1; fi
}
B=$R/src/app/guest/venus/browser.sh
L="--use-angle=vulkan --disable-angle-features=supportsPrimitiveTopologyListRestart"
mkdir -p "$T/bin" "$T/home/.config" "$T/units"
for b in google-chrome-stable chromium; do printf '#!/bin/sh\n' > "$T/bin/$b"; done
printf '#!/bin/sh\necho "$*" >> "%s/calls"\n' "$T" > "$T/bin/systemctl"
chmod +x "$T/bin/"*
env_file() { printf 'OMACVM_VM_TYPE=app\nOMACVM_USER=alice\nOMACVM_GRAPHICS=vulkan\nOMACVM_FEATURE_browser_vulkan=%s\n' "$1" > "$T/env"; }
host() { if [[ $1 == yes ]]; then echo OMACVM_VKBROWSER=1; else echo OMACVM_VKWINDOWS=1; fi > "$T/host.env"; }
# The Venus driver is there when OmacVM's Mesa ICD is (vulkan-virtio.sh --ready).
venus() { if [[ $1 == yes ]]; then touch "$T/icd"; else rm -f "$T/icd"; fi; }
run() { PATH="$T/bin:/usr/bin:/bin" OMACVM_ENV=$T/env OMACVM_HOST_ENV=$T/host.env OMACVM_UNITS=$T/units OMACVM_HOME=$T/home OMACVM_MESA_ICD=$T/icd OMACVM_ETC=$T/etc bash "$B" "$@"; }
flags() { paste -sd'|' "$T/home/.config/$1-flags.conf" 2>/dev/null || echo none; }

env_file on; host yes; venus yes
printf '%s\n' "--ozone-platform=wayland" "--enable-features=A,B" > "$T/dotfile"
ln -s "$T/dotfile" "$T/home/.config/chrome-flags.conf"
expect "before: what check says" "needed chrome lacks its switches" "$(run --status)"
run on
expect "on: Chrome's switches after the user's own" "--ozone-platform=wayland|--enable-features=A,B|$L" "$(flags chrome)"
expect "... a linked flags file stays a link" yes "$([[ -L $T/home/.config/chrome-flags.conf ]] && echo yes)"
expect "... Chromium had no flags file" "$L" "$(flags chromium)"
expect "... Brave is not installed" none "$(flags brave)"
expect "... the unit for each start" "enable omacvm-browser-vulkan.service yes" \
  "$(cat "$T/calls") $([[ -f $T/units/omacvm-browser-vulkan.service ]] && echo yes)"
expect "... what check says" "ok chrome, chromium" "$(run --status)"
before=$(ls -i "$T/dotfile"; flags chrome); run
expect "the next start: nothing to do" "$before" "$(ls -i "$T/dotfile"; flags chrome)"

host no; run
expect "a start without the app's part: OpenGL" "--ozone-platform=wayland|--enable-features=A,B" "$(flags chrome)"
expect "... what check says" "off the app shares no pictures with Vulkan at this start" "$(run --status)"
host yes; venus no; run
expect "a start without a Venus driver: OpenGL" "--ozone-platform=wayland|--enable-features=A,B" "$(flags chrome)"
venus yes; run
expect "a start with both again" "--ozone-platform=wayland|--enable-features=A,B|$L" "$(flags chrome)"

printf '%s\n' "# --use-angle=gl" "$L" > "$T/dotfile"; run
expect "a commented switch is none" "# --use-angle=gl|$L" "$(flags chrome)"
printf '%s\n' "$L" "--foo --use-angle=gl" > "$T/dotfile"; run
expect "the user's own --use-angle: left to the user" "--foo --use-angle=gl" "$(flags chrome)"
expect "... what check says" "ok chromium" "$(run --status)"
printf '%s\n' "$L" "--disable-angle-features=x" > "$T/dotfile"; run
expect "... and ANGLE features of the user's" "--disable-angle-features=x" "$(flags chrome)"
printf '%s' "--foo" > "$T/dotfile"; run
expect "a last line without its newline" "--foo|$L" "$(flags chrome)"
mkdir "$T/etc"; echo "--use-angle=gl" > "$T/etc/chrome-flags.conf"; run
expect "a switch in /etc counts too" "--foo" "$(flags chrome)"
rm "$T/etc/chrome-flags.conf"; run

env_file off; : > "$T/calls"; run off
expect "off: the switches go" "--foo" "$(flags chrome)"
expect "... the unit too" "disable omacvm-browser-vulkan.service no" \
  "$(cat "$T/calls") $([[ -e $T/units/omacvm-browser-vulkan.service ]] && echo yes || echo no)"
expect "... what check says" off "$(run --status)"
: > "$T/calls"; run off
expect "off again: nothing" "--foo " "$(flags chrome) $(cat "$T/calls")"

# The wiring: the installer's step, the app's marker.
# shellcheck disable=SC2016 # the scripts' own text
expect "guest/install.sh: the browser-vulkan step, in app VMs" 1 \
  "$(grep -A1 'want browser-vulkan && \[\[ $TYPE == app \]\]' "$R/src/guest/install.sh" | grep -c 'venus/browser.sh" "${F\[browser-vulkan\]}"')"
expect "Runner.swift: the marker only with Venus on KosmicKrisp and buffers it can share" 1 \
  "$(grep -A1 'if g.venus, Runner.vulkanDriverKind == .kosmicKrisp, Settings.vkWindowsNoCopy, !hdr.on, !direct.on {' "$R/app/app/Sources/OmacVM/Runner.swift" | grep -c 'omacvm.vkbrowser=1')"
(( fail == 0 )) && echo "browser-vulkan: all passed"
exit $fail
