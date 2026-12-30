#!/bin/bash
# omacvm-gestures, guest side. Run as root inside the VM: ./install.sh <desktop-user>
# Idempotent. Installs the daemon (virtual Apple touchpad fed by the Mac helper)
# and Hyprland's 3/4-finger workspace swipes, with the workspaces sliding.
set -euo pipefail
cd "$(dirname "$0")"
U=${1:?usage: install.sh <desktop-user>}
H=$(getent passwd "$U" | cut -d: -f6)
source ../../guest/home-files.sh   # the home is written as the user

../../guest/pkg-add python-evdev
install -m755 omacvm-gestures /usr/local/bin/omacvm-gestures
install -m644 omacvm-gestures.service /etc/systemd/system/omacvm-gestures.service
systemctl daemon-reload
systemctl enable omacvm-gestures >/dev/null 2>&1
systemctl restart omacvm-gestures

I=$H/.config/hypr/input.lua
RUN=/run/user/$(id -u "$U" 2>/dev/null || true)
config() { home_run cat -- "$H"/.config/hypr/*.lua 2>/dev/null | cksum || true; }
before=$(config)
# Omarchy 4.6 sets gestures of its own before the files in ~/.config/hypr, and
# Hyprland keeps the first for a swipe: omacvm_gestures.lua (it says how) lets
# Omarchy's go where a later line asks for the same swipe. The file first, then
# the line that loads it, above the one that loads Omarchy's defaults (as
# Omarchy's own migration finds that one; none: nothing added, Omarchy's swipes
# stay). In a pcall: without the file the rest of hyprland.lua still loads. A
# line for it that is there already, commented out too, stays as it is.
G=$H/.config/hypr/omacvm_gestures.lua; B=$H/.config/hypr/hyprland.lua
DEFAULTS="^[[:space:]]*require[[:space:]]*[(]?[[:space:]]*[\"']default[.]hypr[.]omarchy[\"']"
LOADS="pcall(function() require(\"hypr.omacvm_gestures\") end)  -- OmacVM: a later gesture line wins over Omarchy's own"
if home_grep "$B" -Eq "$DEFAULTS"; then
  home_same "$G" omacvm_gestures.lua || home_put "$G" < omacvm_gestures.lua
  if ! home_grep "$B" -qF 'hypr.omacvm_gestures'; then
    t=$(mktemp)
    awk -v re="$DEFAULTS" -v add="$LOADS" '!done && $0 ~ re { print add; done = 1 } { print }' < <(home_cat "$B") > "$t"
    home_write "$B" < "$t"; rm -f "$t"
  fi
fi
# Each swipe only when no active sideways gesture with that many fingers is
# there yet: Hyprland refuses a second one (a config error on screen), and a
# count given to something else stays so (Omarchy's example moves focus with
# 3 fingers left and right; the swipe out follows what is set, #342).
# Omarchy ships the 3-finger workspace line commented out as an example.
# The daemon reads the gestures as the swipe out does (tables over several
# lines too); "?" (a count it cannot tell): nothing added; without it, a
# one-line check. Omarchy's own that give way do not count, and a line of
# OmacVM's you commented out stays out (that count is Omarchy's again).
missing=()
if taken=$(home_run python3 "$PWD/omacvm-gestures" --sideways "$H" 2>/dev/null); then
  [[ $taken == *"?"* ]] || for n in 3 4; do [[ " $taken " == *" $n "* ]] || missing+=("$n"); done
else
  for n in 3 4; do
    grep -Eq "^[[:space:]]*hl\.gesture\(\{ *fingers *= *$n *, *direction *= *\"(horizontal|horiz|left|l|right|r|swipe)\"" \
      < <(home_run cat -- "$H"/.config/hypr/*.lua 2>/dev/null) || missing+=("$n")
  done
fi
for i in "${!missing[@]}"; do   # below OmacVM's header: Omarchy 4.5's commented example is the same line
  if grep -Eq "^[[:space:]]*--[-[:space:]]*hl\.gesture\(\{ fingers = ${missing[i]}, direction = \"horizontal\", action = \"workspace\" \}\)" \
      < <(home_cat "$I" | sed -n '/^-- OmacVM trackpad: the Mac/,$p'); then unset "missing[i]"; fi
done
if (( ${#missing[@]} )); then
  {
    home_grep "$I" -q "^-- OmacVM trackpad: the Mac's multi-finger" || printf '\n%s\n%s\n' \
      "-- OmacVM trackpad: the Mac's multi-finger gestures arrive on a virtual" \
      "-- touchpad while the VM is full screen. Swipe between workspaces like Spaces."
    for n in "${missing[@]}"; do
      echo "hl.gesture({ fingers = $n, direction = \"horizontal\", action = \"workspace\" })"
    done
  } | home_append "$I"
fi
# The virtual trackpad never taps: a tap or click on the Mac's trackpad comes
# through the VM app's pointer, as macOS's own settings make it. Omarchy 4.5
# leaves tap-to-click at Hyprland's default (on; omarchy-mac's 4.0 had it off),
# so the two still fingers at the start of a pinch, lifted when macOS calls it a
# pinch, were a two-finger tap there: a right click. Unless you set it yourself
# (a line that is not a comment; an hl.device table for it over several lines is
# not seen: OmacVM's line is added too, and the one that loads later wins).
NOTAP='hl.device({ name = "apple-inc.-magic-trackpad-(omacvm)", tap_to_click = false })'
if ! grep -Eq '^[[:space:]]*hl\.device\(.*magic-trackpad-\(omacvm\).*tap_to_click' \
    < <(home_run cat -- "$H"/.config/hypr/*.lua 2>/dev/null); then
  printf '%s\n' '-- OmacVM taps: no tap-to-click on the virtual trackpad (the Mac'"'"'s taps and clicks still count).' \
    "$NOTAP" | home_append "$I"
fi
# Nor do its copies, which an app makes that takes every input device for itself
# (omacvm_glide.lua, #902); not beside a tap setting of yours, for it or for a copy.
if home_grep "$I" -qxF "$NOTAP" && ! grep -Eq '^[[:space:]]*[^[:space:]-].*magic-trackpad-\(omacvm\)-.*tap_to_click' \
    < <(home_run cat -- "$H"/.config/hypr/*.lua 2>/dev/null); then
  echo 'for copy = 1, 9 do hl.device({ name = "apple-inc.-magic-trackpad-(omacvm)-" .. copy, tap_to_click = false }) end' | home_append "$I"
fi
# Omarchy turns the workspace animation off, so a swipe jumped to the next
# workspace when the fingers lifted. Slide like Spaces, unless you set your own.
if ! grep -q 'leaf *= *"workspaces"' < <(home_run cat -- "$H"/.config/hypr/*.lua 2>/dev/null); then
  printf '%s\n' '-- OmacVM trackpad: workspaces slide into place after a swipe, like Spaces.' \
    'hl.animation({ leaf = "workspaces", enabled = true, speed = 4, bezier = "default", style = "slide" })' | home_append "$I"
fi
# Hyprland reloads by itself on a write, but sets its file watches anew at the
# end of each reload: a write during one is lost, and these come right after one
# another. So one more reload after the last, only when something changed.
if [[ $(config) != "$before" ]]; then
  sig=$(ls -t "$RUN/hypr" 2>/dev/null | head -n 1 || true)
  [[ -z $sig ]] || home_run env XDG_RUNTIME_DIR="$RUN" HYPRLAND_INSTANCE_SIGNATURE="$sig" \
    timeout 10 hyprctl reload >/dev/null 2>&1 < /dev/null || true
fi
echo "omacvm-gestures guest side installed"
