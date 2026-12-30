#!/bin/bash
# Offline test of install.sh's Hyprland gesture lines (src/gestures/mac/test.sh):
# it adds a 3 and a 4-finger workspace swipe only for a count that has no
# sideways gesture yet (Hyprland refuses a second one, and a count the user
# gave to something else stays so); run twice, nothing more. Stand-ins for
# the root-only steps (packages, systemd, the daemon's file).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
check() { if eval "$1"; then echo "ok   $2"; else echo "FAIL $2" >&2; fail=1; fi; }
mkdir -p "$T/src/gestures/guest" "$T/src/guest" "$T/bin" "$T/home/u/.config/hypr"
cp "$HERE/install.sh" "$HERE/omacvm-gestures" "$HERE/omacvm_gestures.lua" "$T/src/gestures/guest/"
cp "$HERE/../../guest/home-files.sh" "$T/src/guest/"   # install.sh writes the home through it
# python-evdev stands in for itself: the daemon reads the gestures (--sideways).
mkdir -p "$T/py"
printf '%s\n' 'import itertools' 'n = itertools.count(1)' 'class Any(int):' \
  '    def __getattr__(self, name): return Any(next(n))' '    def __call__(self, *a, **k): return Any(next(n))' \
  'def __getattr__(name): return Any(next(n))' > "$T/py/evdev.py"
printf '#!/bin/sh\nexit 0\n' > "$T/src/guest/pkg-add"; chmod +x "$T/src/guest/pkg-add"
for c in install systemctl chown; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; chmod +x "$T/bin/$c"; done
printf '#!/bin/sh\necho "u:x:1000:1000::%s:/bin/bash"\n' "$T/home/u" > "$T/bin/getent"; chmod +x "$T/bin/getent"
I=$T/home/u/.config/hypr/input.lua
# A running Hyprland: a stand-in hyprctl counts the reloads.
sed -i.bak "s|^RUN=/run/user/.*|RUN=$T/run|" "$T/src/gestures/guest/install.sh"; mkdir -p "$T/run/hypr/sig"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$T/hyprctl" > "$T/bin/hyprctl"
printf '#!/bin/sh\nshift\nexec "$@"\n' > "$T/bin/timeout"; chmod +x "$T/bin/hyprctl" "$T/bin/timeout"
reloads() { grep -cx reload "$T/hyprctl" 2>/dev/null || true; }
run() { PYTHONPATH=$T/py PATH="$T/bin:$PATH" bash "$T/src/gestures/guest/install.sh" u > /dev/null; }
lines() { grep -Ec "^hl\.gesture\(\{ fingers = $1, direction = \"horizontal\", action = \"workspace\" \}\)" "$I" || true; }

printf '%s\n' '-- Enable touchpad gestures for changing workspaces.' \
  '-- hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })' > "$I"
run
check '[[ $(reloads) == 1 ]]' "Hyprland reads its config again once, after the last write (it can miss a write during its own reload)"
check '[[ $(lines 3) == 1 && $(lines 4) == 1 ]]' "a fresh input.lua (only Omarchy's commented example): 3 and 4-finger workspace swipes added"
run
check '[[ $(lines 3) == 1 && $(lines 4) == 1 && $(reloads) == 1 ]]' "... run again: nothing more, no reload"
printf '%s\n' 'hl.gesture({ fingers = 3, direction = "left", action = function() hl.dispatch(hl.dsp.focus({ direction = "l" })) end })' \
  'hl.gesture({ fingers = 3, direction = "right", action = function() hl.dispatch(hl.dsp.focus({ direction = "r" })) end })' > "$I"
run
check '[[ $(lines 3) == 0 && $(lines 4) == 1 ]]' "3 fingers left/right move focus (the user's): only the 4-finger workspace swipe added"
printf '%s\n' 'hl.gesture({ fingers = 4, direction = "swipe", action = "move" })' > "$I"
printf '%s\n' 'hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })' > "$T/home/u/.config/hypr/gestures.lua"
run
check '[[ $(lines 3) == 0 && $(lines 4) == 0 ]]' "4 fingers to moving windows, 3 for workspaces in another file: nothing added"
rm -f "$T/home/u/.config/hypr/gestures.lua"
printf '%s\n' 'require("hypr.input")' 'require("hypr.windowsnap")' > "$T/home/u/.config/hypr/hyprland.lua"
: > "$I"
printf '%s\n' 'hl.gesture({' '  fingers = 3,' '  direction = "swipe",' '  action = { finish = function() snap() end },' '})' \
  > "$T/home/u/.config/hypr/windowsnap.lua"
run
check '[[ $(lines 3) == 0 && $(lines 4) == 1 ]]' "3 fingers snap windows (a table over several lines, another file): only the 4-finger workspace swipe added"
: > "$I"
PATH="$T/bin:$PATH" bash "$T/src/gestures/guest/install.sh" u > /dev/null   # no python-evdev: the one-line check
check '[[ $(lines 3) == 1 && $(lines 4) == 1 ]]' "... without the daemon's reader: the one-line check (misses that table)"

# Omarchy 4.6's own 3 and 4 fingers sideways (its real files, in the home as a checkout):
# OmacVM's lines are added all the same, and omacvm_gestures.lua, loaded above Omarchy's
# defaults, lets Omarchy's give way (what then happens: test-omarchy-swipes.py).
O46=$HERE/../../tests/omarchy-shell/omarchy-1b37ae97; HY=$T/home/u/.config/hypr
mkdir -p "$T/home/u/.local/share"; cp -R "$O46" "$T/home/u/.local/share/omarchy"
fresh() { rm -f "$HY"/*.lua; cp "$O46/config/hypr/hyprland.lua" "$O46/config/hypr/input.lua" "$HY/"; }
above() { grep -B1 -xF 'require("default.hypr.omarchy")' "$HY/hyprland.lua" | head -1; }
fresh; rm -f "$T/hyprctl"; run
check '[[ $(lines 3) == 1 && $(lines 4) == 1 ]]' "Omarchy 4.6 as it ships: 3 and 4-finger workspace swipes added"
check '[[ $(above) == "pcall(function() require(\"hypr.omacvm_gestures\") end)"* ]] && cmp -s "$HY/omacvm_gestures.lua" "$HERE/omacvm_gestures.lua"' \
  "... omacvm_gestures.lua there, loaded in the line above Omarchy's defaults"
check 'cmp -s <(grep -v omacvm_gestures "$HY/hyprland.lua") "$O46/config/hypr/hyprland.lua"' "... the rest of hyprland.lua as it was"
cp "$HY/input.lua" "$T/i"; cp "$HY/hyprland.lua" "$T/h"; touch -t 202601010000 "$HY/"*.lua; run
check 'cmp -s "$HY/input.lua" "$T/i" && cmp -s "$HY/hyprland.lua" "$T/h" && [[ -z $(find "$HY" -name "*.lua" -newer "$T/i") && $(reloads) == 1 ]]' "... run again: nothing written, no reload"
sed 's/^\(hl.gesture({ fingers = 4, direction = "horizontal"\)/-- \1/' "$T/i" > "$HY/input.lua"; run
check '[[ $(lines 3) == 1 && $(lines 4) == 0 ]]' "OmacVM's 4-finger line commented out: stays out (Omarchy's 4 fingers)"
sed 's/^pcall(.*omacvm_gestures.*/  &  mine/' "$T/h" > "$HY/hyprland.lua"; run
check '[[ $(grep -c omacvm_gestures "$HY/hyprland.lua") == 1 ]]' "the load line edited by the user: no second one"
fresh; sed 's/^-- \(hl.gesture\)/\1/' "$O46/config/hypr/input.lua" > "$HY/input.lua"; run
check '[[ $(lines 3) == 0 && $(lines 4) == 1 ]]' "Omarchy's suggested edit (3 fingers move the focus): only the 4-finger swipe added"
fresh; grep -v 'require("default.hypr.omarchy")' "$O46/config/hypr/hyprland.lua" > "$HY/hyprland.lua"; cp "$HY/hyprland.lua" "$T/h"; run
check 'cmp -s "$HY/hyprland.lua" "$T/h" && [[ ! -e $HY/omacvm_gestures.lua ]]' "no line that loads Omarchy's defaults: hyprland.lua left as it is"
rm -rf "$T/home/u/.local"

# No tap-to-click on the virtual trackpad (Omarchy 4.5 leaves Hyprland's default on:
# the start of a pinch was a two-finger tap, a right click). Once; the user's own kept.
rm -f "$T/home/u/.config/hypr/"*.lua
notap() { grep -cxF 'hl.device({ name = "apple-inc.-magic-trackpad-(omacvm)", tap_to_click = false })' "$I" || true; }
: > "$I"
run
check '[[ $(notap) == 1 ]]' "tap-to-click off for the virtual trackpad"
run
check '[[ $(notap) == 1 ]]' "... run again: nothing more"
printf '%s\n' 'hl.device({ name = "apple-inc.-magic-trackpad-(omacvm)", tap_to_click = true })' > "$T/home/u/.config/hypr/mine.lua"
: > "$I"
run
check '[[ $(notap) == 0 ]]' "the user's own tap setting for it (another file): nothing added"
rm -f "$T/home/u/.config/hypr/mine.lua"
: > "$I"
printf '%s\n' 'hl.device({ name = "apple-inc.-magic-trackpad-(omacvm)", accel_profile = "flat", natural_scroll = true,' \
  '            scroll_factor = 0.656 })' > "$T/home/u/.config/hypr/omacvm_glide.lua"
run
check '[[ $(notap) == 1 ]]' "scroll momentum's settings for the trackpad (no tap there): added"
: > "$I"
printf '%s\n' '-- hl.device({ name = "apple-inc.-magic-trackpad-(omacvm)", tap_to_click = false })' > "$T/home/u/.config/hypr/mine.lua"
run
check '[[ $(notap) == 1 ]]' "a commented-out tap line (not a setting): added"
rm -f "$T/home/u/.config/hypr/mine.lua"
# The tap line first, a swipe added later: the gesture block still gets its header.
printf '%s\n' 'hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })' \
  'hl.gesture({ fingers = 4, direction = "horizontal", action = "workspace" })' > "$I"
run
grep -v 'fingers = 3' "$I" > "$T/i" && cat "$T/i" > "$I"
run
check 'grep -q "^-- OmacVM trackpad: the Mac" "$I" && [[ $(lines 3) == 1 && $(notap) == 1 ]]' "a swipe added after the tap line: with its header"
# Another app's copies of the trackpad (…-1, …-2 in Hyprland) get the trackpad's settings (#902).
# LUA: a Lua 5.5 (CI's guest job builds one); else lua on PATH, if any.
LUA=${LUA:-$(command -v lua || true)}
if [[ -n $LUA ]]; then
  cat > "$T/device.lua" <<'EOF'
-- device.lua NAME FILE...: what Hyprland has for the device NAME after these files (it looks a name up as it is).
local set, noop = {}, function() end
hl = setmetatable({ device = function(t)
  set[t.name] = set[t.name] or {}
  for k, v in pairs(t) do set[t.name][k] = v end
end }, { __index = function() return noop end })
o = { window = noop }
for i = 2, #arg do dofile(arg[i]) end
local d = set[arg[1]] or {}
print("natural " .. tostring(d.natural_scroll) .. ", " .. tostring(d.accel_profile) .. ", factor " ..
      tostring(d.scroll_factor) .. ", tap " .. tostring(d.tap_to_click))
EOF
  device() { HOME=$T/home/u "$LUA" "$T/device.lua" "apple-inc.-magic-trackpad-(omacvm)$1" "$I" "$HERE/omacvm_glide.lua" 2>&1; }
  : > "$I"
  run
  own=$(device "")
  check '[[ $own == "natural true, flat, factor "[0-9]*", tap false" ]]' "the trackpad: $own"
  for n in 1 2; do
    copy=$(device "-$n")
    check '[[ $copy == "$own" ]]' "... its copy -$n: $copy"
  done
  # The line of an older OmacVM is there: the copies' line comes with the next Update VM, once.
  sed 's/^for copy/-- for copy/' "$I" > "$T/i" && cat "$T/i" > "$I"
  run; run
  check '[[ $(notap) == 1 && $(device "-1") == "$own" && $(grep -c "^for copy" "$I") == 1 ]]' "an older OmacVM's line (the copies' commented out): the copies' added once"
  sed 's/\(for copy.*tap_to_click = \)false/\1true/' "$I" > "$T/i" && cat "$T/i" > "$I"
  run
  check '[[ $(device "-1") == *"tap true" ]]' "... edited by the user: kept"
  printf '%s\n' 'hl.device({ name = "apple-inc.-magic-trackpad-(omacvm)", tap_to_click = true })' > "$I"
  run
  check '[[ $(device "") == *"tap true" && $(device "-1") != *"tap false" ]]' "the user's own tap setting: no line for the copies"
else echo "skip the trackpad's copies (no lua; LUA=path)"
fi
# LUAC: a Lua 5.5 luac (CI's guest job builds one); else luac on PATH, if any.
LUAC=${LUAC:-$(command -v luac || true)}
if [[ -n $LUAC ]]; then
  check '"$LUAC" -p "$I"' "input.lua parses as Lua ($("$LUAC" -v 2>&1 | head -1))"
else echo "skip input.lua parses as Lua (no luac; LUAC=path)"
fi
exit $fail
