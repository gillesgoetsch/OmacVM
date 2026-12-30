#!/bin/bash
# omacvm check's "workspace swipes" line (src/guest/check.sh, swipes_line and the
# line that calls it): which finger counts switch workspaces and whose lines do it,
# from the gestures daemon's own reader. Omarchy 4.6 brings swipes of its own
# (3 fingers for workspaces, 4 take the window along): a VM that works as Omarchy
# ships it is no failure. An older daemon in the VM has no --swipes and is never
# started by the check. The reader itself: src/gestures/guest/test-swipe-out.py.
#   src/tests/workspace-swipes.sh
#   OMACVM_SRC=DIR src/tests/workspace-swipes.sh   against another checkout's src/
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
SRC=$(cd "${OMACVM_SRC:-$R}/src" && pwd)
O46=$R/src/tests/omarchy-shell/omarchy-1b37ae97
T=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-workspace-swipes.XXXXXX")
trap 'rm -rf "$T"' EXIT
fail=0
H=$T/home; D=$H/.config/hypr
OURS='hl.gesture({ fingers = 3, direction = "horizontal", action = "workspace" })
hl.gesture({ fingers = 4, direction = "horizontal", action = "workspace" })'

awk '/^swipes_line\(\) \{/ {on=1} on {print} on && /^}$/ {exit}' "$SRC/guest/check.sh" > "$T/fn.sh"
if [[ ! -s $T/fn.sh ]]; then echo "FAIL no swipes_line in check.sh"; exit 1; fi
# shellcheck disable=SC1091
source "$T/fn.sh"
# python-evdev and the VM's own Omarchy folder stand in; the daemon is the real one.
mkdir -p "$T/py" "$T/bin"
printf '%s\n' 'import itertools' 'n = itertools.count(1)' 'class Any(int):' \
  '    def __getattr__(self, name): return Any(next(n))' '    def __call__(self, *a, **k): return Any(next(n))' \
  'def __getattr__(name): return Any(next(n))' > "$T/py/evdev.py"
sed "s|/usr/share/omarchy|$T/omarchy|g" "$SRC/gestures/guest/omacvm-gestures" > "$T/bin/omacvm-gestures"
printf '#!/bin/sh\necho started >> "%s"\n' "$T/started" > "$T/bin/older"
chmod +x "$T/bin/"*
as_user() { PYTHONPATH=$T/py "$@"; }
OMARCHY_GESTURES=$T/omarchy/default/hypr/gestures.lua
omarchy() {   # 4.6: Omarchy's own gestures; 4.5: none
  rm -rf "$T/omarchy" "$H"; mkdir -p "$D"; cp -R "$O46" "$T/omarchy"
  cp "$O46/config/hypr/hyprland.lua" "$O46/config/hypr/input.lua" "$D/"
  [[ $1 == 4.6 ]] || { rm "$OMARCHY_GESTURES"; sed '/default.hypr.gestures/d' "$O46/default/hypr/omarchy.lua" > "$T/omarchy/default/hypr/omarchy.lua"; }
}
expect() {   # WHAT WANT-STATUS TEXT [DAEMON]
  local got; got=$(swipes_line "$H" "$T/bin/${4:-omacvm-gestures}")
  if [[ ${got%%$'\t'*} == "$2" && $got == *"$3"* ]]; then echo "ok   $1"
  else echo "FAIL $1: want '$2 ... $3', got '$got'"; fail=1; fi
}

omarchy 4.6
expect "Omarchy 4.6 as it ships: ok, its 3 fingers" ok "3 fingers left/right switch workspaces (Omarchy's own); 4 fingers left/right take the window"
expect "... an older daemon in the VM: ok" ok "workspace gestures configured" older
printf '%s\n' "$OURS" >> "$D/input.lua"
expect "... under OmacVM's lines from before 4.6: what really happens" ok "3 fingers left/right switch workspaces (Omarchy's own)"
cp "$SRC/gestures/guest/omacvm_gestures.lua" "$D/"
awk '/^require\("default.hypr.omarchy"\)/ { print "pcall(function() require(\"hypr.omacvm_gestures\") end)" } { print }' "$O46/config/hypr/hyprland.lua" > "$D/hyprland.lua"
expect "... with omacvm_gestures.lua: OmacVM's 3 and 4" ok "3 and 4 fingers left/right switch workspaces (OmacVM's lines"
omarchy 4.6
sed -i.bak 's/hl\.dsp\.focus/hl.dsp.go/; s/hl\.dsp\.window\.move/hl.dsp.window.go/' "$OMARCHY_GESTURES"
expect "Omarchy writes its functions another way: ok, no claim about them" ok "3 and 4 fingers left/right do something OmacVM cannot read (Omarchy's own)"
omarchy 4.5
printf '%s\n' "$OURS" >> "$D/input.lua"
expect "Omarchy 4.5 with OmacVM's lines: ok, 3 and 4" ok "3 and 4 fingers left/right switch workspaces (OmacVM's lines"
expect "... an older daemon: ok" ok "workspace gestures configured" older
omarchy 4.5
expect "no swipe at all: bad, with what to do" bad "omacvm apply"
expect "... an older daemon: bad" bad "omacvm apply" older
printf '%s\n' 'hl.gesture({ fingers = 3, direction = "horizontal", action = "move" })' > "$D/mine.lua"
echo 'require("hypr.mine")' >> "$D/hyprland.lua"
expect "3 fingers for something of the user's, nothing for workspaces: a warning that names the file" warn "yours: ~/.config/hypr/mine.lua"
printf '%s\n' "for _, n in ipairs({ 3, 4 }) do" 'hl.gesture({ fingers = n, direction = "horizontal", action = "workspace" })' end > "$D/mine.lua"
expect "a count that is not written out: ok, no claim about it" ok "workspace gestures configured"
if [[ -e $T/started ]]; then echo "FAIL the check started a daemon that has no --swipes"; fail=1
else echo "ok   a daemon without --swipes is never started"; fi
blk=$(awk '/^if \[\[ \$GESTURES == on \]\]; then$/ {b = ""; on = 1} on {b = b $0 "\n"} on && /^else skip "trackpad gestures"/ {printf "%s", b; on = 0}' "$SRC/guest/check.sh")
if grep -q 'swipes_line "\$H" /usr/local/bin/omacvm-gestures)' <<<"$blk" && grep -q 'warn "workspace swipes"' <<<"$blk"; then
  echo "ok   check.sh's gestures block says the line"
else echo "FAIL check.sh's gestures block has no workspace swipes line"; fail=1; fi
(( fail == 0 )) && echo "workspace-swipes: all passed"
exit $fail
