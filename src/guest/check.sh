#!/bin/bash
# OmacVM, guest side check: is every feature in place and working right now?
# Run as root inside the VM while the desktop user is logged in (check.sh on
# the Mac does that over SSH):
#   guest/check.sh --user NAME [--tsv]
# One line per feature (ok / WARN / FAIL / skip); exits 1 if anything failed
# (WARN: works, but not as it should; does not fail the check). --tsv:
# "status<TAB>name<TAB>detail<TAB>human<TAB>feature" lines (human = 1: only a
# person can fix it; feature = the features.tsv name the line belongs to, empty
# for the VM in general) and "section<TAB>title", for omacvm check --json and
# the control centre.
set -uo pipefail
U=""; TSV=0
while (( $# )); do
  case $1 in
    --user) U=$2; shift 2 ;;
    --tsv) TSV=1; shift ;;
    *) echo "usage: guest/check.sh --user NAME [--tsv]" >&2; exit 2 ;;
  esac
done
id "$U" >/dev/null 2>&1 || { echo "guest/check.sh: --user must be the desktop user" >&2; exit 2; }
H=$(getent passwd "$U" | cut -d: -f6); RUN=/run/user/$(id -u "$U")
fails=0; FEATURE=""   # the feature the next lines belong to
line() {   # STATUS LABEL NAME DETAIL [human]
  if (( TSV )); then printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$3" "$4" "${5:+1}" "$FEATURE"
  else printf '  %-5s %-24s %s\n' "$2" "$3" "$4"; fi
}
ok()   { line ok ok "$1" "${2:-}"; }
bad()  { line fail FAIL "$1" "${2:-}" "${3:-}"; fails=$((fails + 1)); }
skip() { line skip skip "$1" "${2:-}" "${3:-}"; }
warn() { line warn WARN "$1" "${2:-}" "${3:-}"; }
# check NAME DETAIL COMMAND...: ok if the command succeeds
check() { local n=$1 d=$2; shift 2; if "$@" >/dev/null 2>&1; then ok "$n" "$d"; else bad "$n" "$d"; fi; }
section() { if (( TSV )); then printf 'section\t%s\n' "$1"; else printf '%s\n' "$1"; fi; }
# In the desktop user's session, with Omarchy's and Hyprland's environment.
as_user() {
  local sig; sig=$(ls -t "$RUN/hypr" 2>/dev/null | head -1)
  sudo -u "$U" env HOME="$H" XDG_RUNTIME_DIR="$RUN" WAYLAND_DISPLAY=wayland-1 \
    HYPRLAND_INSTANCE_SIGNATURE="$sig" \
    bash -c 'source /usr/share/omarchy/default/bash/env-bootstrap 2>/dev/null; exec "$@"' _ "$@"
}
user_active() { systemctl --user -M "$U@" is-active "$1" >/dev/null 2>&1; }
# When a queued bar widget comes: after the unlock while a job waits for it
# (guest/restart-shell.sh), else at the next login.
queued_when() {
  if user_active omacvm-restart-shell.service; then echo "right after the next unlock"; else echo "log out and in"; fi
}
connected_to() { ss -Htn state established "dst $1:$2" | grep -q .; }
# "Night Shift toggle" (#748): what the menu's Nightlight and a night light key
# run. Omarchy puts its own bin first on the session's PATH; omacvm_vm.lua puts
# OmacVM's folder (the Bridge's toggle) ahead of it. Read from the PATH of the
# running Omarchy shell (the menu runs there; "-": no shell) and Hyprland's
# binds (Omarchy 4.0 has Super+Ctrl+N "Toggle nightlight"; 4.5 none, that key
# is its Network panel).
OMARCHY_OVERRIDES=/usr/local/lib/omacvm/omarchy-overrides
nightlight_line() {   # SHELL_PATH BINDS_JSON
  local w key
  if [[ ! -x $OMARCHY_OVERRIDES/omarchy-toggle-nightlight ]]; then
    bad "Night Shift toggle" "OmacVM's night light toggle is not installed: omacvm apply"; return
  fi
  if [[ $1 == - ]]; then skip "Night Shift toggle" "no Omarchy shell running"; return; fi
  w=$(PATH=$1; command -v omarchy-toggle-nightlight 2>/dev/null)
  if [[ $w != "$OMARCHY_OVERRIDES/omarchy-toggle-nightlight" ]]; then
    if [[ $(queued_when) == "log out and in" ]]; then
      warn "Night Shift toggle" "the shell runs Omarchy's own night light (hyprsunset), not the Mac's Night Shift: log out and in" human
    else
      warn "Night Shift toggle" "the shell runs Omarchy's own night light (hyprsunset) until it restarts, right after the next unlock"
    fi
    return
  fi
  # The first bind whose description or command names the night light, as Super+Ctrl+N.
  key=$(jq -r 'def has(b): ((.modmask // 0) / b | floor) % 2 == 1;
    [.[]? | select(((.description // "") + " " + (.arg // "") | test("night ?light"; "i")))
     | [(if has(64) then "Super" else empty end), (if has(4) then "Ctrl" else empty end),
        (if has(8) then "Alt" else empty end), (if has(1) then "Shift" else empty end), .key] | join("+")]
    | first // empty' <<<"$2" 2>/dev/null)
  if [[ -n $key ]]; then ok "Night Shift toggle" "the menu's Nightlight and $key drive the Mac"
  else ok "Night Shift toggle" "the menu's Nightlight and the bar's Night Shift drive the Mac (no key for it)"; fi
}
ev_device() { grep -q "^N: Name=\"$1\"" /proc/bus/input/devices; }
# missing_pkgs PKG...: why a feature is not set up when pacman could not
# install what it needs ("" when all are there): what guest/pkg-add says is in
# the way now, with the way out. Nothing in its way: setting the feature up
# again installs them, unless the VM's package list is older than the mirrors
# (every download a 404, seen only when tried): a whole system update helps
# there (2026-10-08: camera and Chromium video on a 2.9.1 VM after its update),
# and only there (#910: a VM just updated was told to update).
PKG_ADD=${OMACVM_PKG_ADD:-/usr/local/share/omacvm/guest/pkg-add}
missing_pkgs() {
  local m why=""
  m=$(pacman -T "$@" 2>/dev/null | paste -sd' ' -)
  [[ -n $m ]] || return 0
  # An older OmacVM in the VM has no --why: it would install them.
  ! grep -qs -- '^  --why)' "$PKG_ADD" || why=$("$PKG_ADD" --why "$@" 2>&1 | tail -1)
  if [[ -n $why ]]; then echo "${why#OmacVM: }"
  else echo "$m not installed: r on this row installs them (omacvm apply on the Mac); if it cannot, omarchy update first, then r again"; fi
}

[[ -r /etc/omacvm/env ]] || { bad "OmacVM guest side" "not installed (run omacvm apply on the Mac)"; exit 1; }
source /etc/omacvm/env
HOST=$OMACVM_HOST; TYPE=$OMACVM_VM_TYPE
# The VM's default gateway, as Gestures' default_gateway() picks it: the
# lowest metric among default routes whose card has a link. After the app
# switches networks the old card's route stays listed (first) for seconds.
SYS_NET=/sys/class/net
default_gateway() {
  local m via dev c
  ip -4 route show default 2>/dev/null |
    awk '{ v = d = ""; m = 0
           for (i = 1; i < NF; i++) { if ($i == "via") v = $(i + 1); if ($i == "dev") d = $(i + 1); if ($i == "metric") m = $(i + 1) }
           if (v != "") print m, v, d }' |
    while read -r m via dev; do
      c=$(cat "$SYS_NET/$dev/carrier" 2>/dev/null) || c=1   # no carrier to read: count it
      if [[ $c == 1 ]]; then echo "$m $via"; fi
    done | sort -n | awk '{ print $2; exit }'
}
# OmacVM.app on its fast network (vmnet): the Mac is the gateway 192.168.77.1.
GW=$(default_gateway)
[[ $TYPE == app && $GW == 192.168.77.1 ]] && HOST=$GW
# OmacVM.app gives the VM a feature's link to the Mac only when the VM starts
# (its port, or the battery/camera port): one turned on while the VM ran waits
# for the next start. "port": a port on the Mac's 127.0.0.1, which the fast
# network does not gate.
restart_hint() {
  [[ $TYPE == app ]] || return 0
  [[ ${1:-} == port && $HOST == 192.168.77.1 ]] && return 0
  printf '; turned on while the VM was running? shut it down and start it again'
}
# Where Omanotch's hidden NOTCH output sits next to the built-in display $2,
# from `hyprctl monitors all -j` ($1); $3 is the VM type. Prints "over" (on
# the display's top edge: the app's fallback),
# "above" (right above it, touching its top edge: OmacVM.app, notchcast's
# notch-place.h) or nothing when NOTCH is anywhere else.
notch_spot() {
  jq -r --arg b "$2" --arg t "$3" '
    (.[] | select(.name == "NOTCH")) as $n | (.[] | select(.name == $b)) as $m
    | ($n.y + $n.height / $n.scale - $m.y) as $gap
    | if $n.x != $m.x or $n.width != $m.width then empty
      elif $n.y == $m.y then "over"
      elif $t == "app" and $gap > -1 and $gap < 1 then "above"
      else empty end' <<<"$1" 2>/dev/null | head -1
}
# Omarchy 4.5 (#760): the strip's workspaces widget in the bar copy ($2) has
# the patch, but the bar fell back to Omarchy's (`notchbar state` $1 says
# "workspaces": "omarchy"), so it does not load. Each line of the state on its
# own: Qt's locale warning can come first. Gone or unpatched is copies.py's line.
notch_ws_unloaded() {
  [[ $(jq -rR 'fromjson? | .workspaces // empty' <<<"$1" 2>/dev/null) == omarchy ]] && grep -qs omarchy-notch-bar "$2"
}
# The JSON object an `omarchy-shell` answer (stdin) holds, on one line; nothing
# when it has none. Each line on its own: without a UTF-8 locale (omacvm check
# over ssh) Qt's locale warning comes first, and plain jq stops at it (#769).
shell_json() { jq -cR 'fromjson? | objects' 2>/dev/null | tail -n 1; }
FAST_NET=${OMACVM_FEATURE_fast_network:-off}
# Features chosen at setup (VMs set up before the choices existed: the defaults
# they were built with).
BRIDGE=${OMACVM_FEATURE_bridge:-on}; WALLPAPER=${OMACVM_FEATURE_wallpaper:-on}
GESTURES=${OMACVM_FEATURE_gestures:-on}
# no-idle-lock was idle-lock before 3.0.1, on and off the other way round.
NO_IDLE_LOCK=${OMACVM_FEATURE_no_idle_lock:-$( [[ ${OMACVM_FEATURE_idle_lock:-on} == off ]] && echo on || echo off)}
THP_KERNEL=${OMACVM_FEATURE_thp_kernel:-}; AUTOLOGIN=${OMACVM_FEATURE_autologin:-}
GLIDE=${OMACVM_FEATURE_scroll_momentum:-${OMACVM_FEATURE_glide:-off}}; OMANOTCH=${OMACVM_FEATURE_omanotch:-}
CONTROL=${OMACVM_FEATURE_control_centre:-off}
MAC_CLOCK=${OMACVM_FEATURE_mac_clock:-off}; CAMERA=${OMACVM_FEATURE_camera:-off}; BATTERY=${OMACVM_FEATURE_battery:-off}
EXT_BRIGHTNESS=${OMACVM_FEATURE_external_brightness:-off}
LOGO_LIGHT=${OMACVM_FEATURE_logo_light:-off}
TOUCH_ID=${OMACVM_FEATURE_touch_id:-off}
CHROMIUM_VIDEO=${OMACVM_FEATURE_chromium_video:-on}

section "Session ($TYPE VM, the Mac is $HOST)"
if pgrep -u "$U" -x Hyprland >/dev/null; then ok "Hyprland" "running for $U"
else bad "Hyprland" "not running for $U: log in first, the checks below need the session"; fi
check "Omarchy shell" "answers" as_user omarchy-shell shell ping
# Which Omarchy, from where (3.4.0): Omarchy 4.5 on Omarchy's own aarch64
# repos, platform aarch64 (never Apple's files); a 4.0 VM from omarchy-mac
# moves in OmacVM.app (guest/omarchy-move.sh, whose journal says how far).
om_v=$(pacman -Q omarchy 2>/dev/null | awk '{ print $2 }'); om_v=${om_v%-*}
om_c=$(sed -n 's|^Server = https://pkgs.omarchy.org/\([a-z]*\)/.*|\1|p' /etc/pacman.conf 2>/dev/null | head -1)
om_mv=$(cat /var/lib/omacvm/move-4.5/state 2>/dev/null)
[[ $om_mv == running ]] && flock -n /var/lib/omacvm/move-4.5/lock true 2>/dev/null && om_mv=interrupted
# Stopped after its package switch and kept as it was (OmacVM.app's Keep This
# Disk, omarchy-move.sh keep): the move is over, the checks of 4.5 below.
[[ $om_mv =~ ^(failed|interrupted|stopped)$ && -e /var/lib/omacvm/move-4.5/kept ]] && om_mv=kept
if [[ $om_mv == running ]]; then warn "Omarchy" "${om_v:-?}: the move to Omarchy 4.5 runs now ($(cat /var/lib/omacvm/move-4.5/phase 2>/dev/null))"
elif [[ $om_mv == failed || $om_mv == interrupted || $om_mv == stopped ]]; then
  warn "Omarchy" "${om_v:-?}: the move to Omarchy 4.5 stopped at '$(cat /var/lib/omacvm/move-4.5/phase 2>/dev/null)': Resume or Undo in OmacVM.app"
elif [[ $om_v =~ ^([0-9]+)\.([0-9]+) ]] && (( BASH_REMATCH[1] > 4 || (BASH_REMATCH[1] == 4 && BASH_REMATCH[2] >= 5) )); then
  om_p=$(omarchy-hw-platform 2>/dev/null)
  if grep -qiE 'asahi|aarch64-apple|^\[omarchy-aarch64\]' /etc/pacman.conf /etc/pacman.d/mirrorlist 2>/dev/null; then
    bad "Omarchy" "$om_v, but pacman.conf names Apple's or omarchy-mac's repos (Update VM)"
  elif [[ $om_p != aarch64 ]]; then bad "Omarchy" "$om_v, platform '${om_p:-unknown}', not aarch64"
  else ok "Omarchy" "$om_v, Omarchy's aarch64 repos (${om_c:-?}), platform aarch64"; fi
  # omarchy-mac 4.0's factory snapshot: the move removes it (Omarchy 4.5's
  # Factory Reset would put 4.0 back; the move's journal says what it found);
  # the 4.5 route makes none.
  if om_sv=$(btrfs subvolume list / 2>/dev/null); then
    om_f=$(cat /var/lib/omacvm/move-4.5/factory 2>/dev/null)
    if ! sed -n 's/^ID [0-9]* .* path //p' <<<"$om_sv" | sed 's|^<FS_TREE>/||' | grep -qx '@factory'; then
      ok "factory reset" "no factory snapshot: Omarchy's Factory Reset has nothing to go back to and changes nothing"
    elif [[ $om_f == kept ]]; then
      ok "factory reset" "a factory snapshot of Omarchy 4.5 (@factory, not OmacVM's): Omarchy's Factory Reset goes back to it"
    elif [[ $om_f == left ]]; then
      warn "factory reset" "omarchy-mac 4.0's factory snapshot (@factory) is still there (the move could not remove it, /var/log/omacvm-move-45.log): Omarchy's Factory Reset would go back to Omarchy 4.0"
    else
      warn "factory reset" "a factory snapshot (@factory) is there: Omarchy's Factory Reset goes back to the Omarchy it holds, which may be older than ${om_v}"
    fi
  fi
elif grep -q '^\[omarchy-aarch64\]' /etc/pacman.conf 2>/dev/null; then
  om_l=$(awk '/^\[omarchy-aarch64\]/ { s = 1; next } /^\[/ { s = 0 } s && /^Server/ { n = split($0, p, "/"); print p[n]; exit }' /etc/pacman.conf)
  if [[ $TYPE == app ]]; then warn "Omarchy" "${om_v:-?} from omarchy-mac (${om_l:-?}): Move to Omarchy 4.5 in OmacVM.app"
  else ok "Omarchy" "${om_v:-?} from omarchy-mac (${om_l:-?})"; fi
else
  skip "Omarchy" "${om_v:-no omarchy package} (repos: neither Omarchy's aarch64 nor omarchy-mac's)"
fi
# An Omarchy newer than any this OmacVM knows (#877: 4.6 came out before
# OmacVM's patches for it): a warning, no block. check.sh also runs piped
# from the Mac (cmd/check.sh), so the list lives here.
# >>> omarchy-known (src/tests/omarchy-known.sh)
# The Omarchy versions this OmacVM knows, major.minor, oldest first: the one
# list. Add the new one when OmacVM supports it.
OMARCHY_KNOWN="4.0 4.5 4.6"
omarchy_newer() {   # VERSION (pacman's, 4.6.0-1): the newest known on stdout when VERSION is newer
  local n=${OMARCHY_KNOWN##* } a b
  [[ $1 =~ ^([0-9]+)\.([0-9]+) ]] || return 0
  a=$((10#${BASH_REMATCH[1]})) b=$((10#${BASH_REMATCH[2]}))
  [[ $n =~ ^([0-9]+)\.([0-9]+)$ ]] || return 0
  (( a > 10#${BASH_REMATCH[1]} || (a == 10#${BASH_REMATCH[1]} && b > 10#${BASH_REMATCH[2]}) )) && echo "$n"
  return 0
}
# <<< omarchy-known
om_k=$(omarchy_newer "${om_v:-}")
if [[ -n $om_k ]]; then
  warn "Omarchy version" "$om_v is newer than $om_k, the newest Omarchy this OmacVM knows: Omanotch and the display panel may not fit it yet; wait for an OmacVM update, then Update VM"
fi
# Omarchy's shell colours (#376). Qt 6.12's QtQuick has a Color of its own,
# which hides Omarchy's in every file that imports both: each colour the shell
# reads is undefined (these lines in its log), and its bar, menus, OSD and
# notifications draw empty. guest/shell-colors.py fixes Omarchy's files.
COLOR_ERRORS="Unable to assign \[undefined\] to QColor|TypeError: Cannot read property '([a-z]+\.[a-z.-]+|background|foreground|text[A-Za-z]*|border[A-Za-z]*|accent|active|muted|urgent|scrim|countdown|placeholder|selection|selected[A-Za-z]*|unselected[A-Za-z]*)' of undefined"
# The running Omarchy shell's log (quickshell's folder for its pid), or nothing.
shell_log() {
  local d
  for d in "$RUN"/quickshell/by-pid/*; do
    [[ -d /proc/${d##*/} && -r $d/log.log ]] || continue
    grep -qm1 'Launching config: .*omarchy.*/shell\.qml' "$d/log.log" && { echo "$d/log.log"; return; }
  done
}
# shell_colors LOG FIX: the row for the colour errors in LOG; FIX is
# shell-colors.py --status ("" when this VM does not have it yet).
shell_colors() {
  local n what qt=${2%%,*}
  n=$(grep -cE "$COLOR_ERRORS" "$1")
  what="$n colour errors since the shell started"
  [[ -n $2 ]] || { grep -qs '"QtQuick/Color ' "$QT_QUICK_TYPES" && qt="qtquick-color yes"; }
  if (( n == 0 )); then ok "shell colours" "no colour errors since the shell started"
  elif [[ $qt != "qtquick-color yes" ]]; then
    warn "shell colours" "$what (not Qt 6.12's #376: a plugin's? the shell's log: $1)"
  elif [[ $2 == *", to patch 0,"* ]]; then
    bad "shell colours" "$what: it started before OmacVM fixed Omarchy's files for Qt 6.12 (#376); restart it: omarchy restart shell (or log out and in)"
  else
    bad "shell colours" "$what: the bar, menus and pop-ups draw empty (Qt 6.12's QtQuick Color hides Omarchy's, #376); fix: omacvm apply (OmacVM.app: Update VM), then the shell restarts"
  fi
}
QT_QUICK_TYPES=/usr/lib/qt6/qml/QtQuick/plugins.qmltypes
if [[ -z $(shell_log) ]]; then skip "shell colours" "no log of a running Omarchy shell"
else shell_colors "$(shell_log)" "$(/usr/local/lib/omacvm/shell-colors.py --status 2>/dev/null)"; fi
# omacvm check's "trackpad taps" line: prints "status<TAB>detail" for the
# Hyprland config in DIR (~/.config/hypr). The virtual trackpad never taps (taps
# and clicks come from the Mac): Omarchy 4.5 leaves Hyprland's tap-to-click on, and
# the short lifts of the virtual fingers (the start of a pinch) were taps there, a
# right click. Lines that are comments do not count. src/tests/trackpad-taps.sh.
taps_line() {
  local re='^[[:space:]]*hl\.device\(.*magic-trackpad-\(omacvm\).*tap_to_click'
  if grep -Erqs "$re *= *false" "$1"; then printf 'ok\t%s\n' "off on the virtual trackpad"
  elif grep -Erqs "$re" "$1"; then
    printf 'warn\t%s\n' "on for the virtual trackpad (your setting): a pinch can start with a right click"
  else printf 'bad\t%s\n' "not set for the virtual trackpad: on Omarchy 4.5 a pinch starts with a right click; Update VM (omacvm apply)"; fi
}
# swipes_line HOME DAEMON: the "workspace swipes" line, "status<TAB>detail": which finger
# counts switch workspaces and whose lines do it, as the gestures daemon reads Hyprland's
# config (its --swipes; Omarchy 4.6 brings swipes of its own). A daemon without --swipes
# (an older OmacVM in the VM: any other option starts it) or a config it cannot tell from:
# is there such a line at all. src/tests/workspace-swipes.sh.
swipes_line() {
  local said=""
  if grep -qsF '"--swipes"' "$2"; then said=$(as_user "$2" --swipes "$1" 2>/dev/null); fi
  case $said in ok$'\t'*|warn$'\t'*|bad$'\t'*) printf '%s\n' "$said"; return ;; esac
  if grep -Erqs '^[[:space:]]*hl\.gesture\(.*(action *= *"workspace"|hl\.dsp\.focus\(\{ *workspace *=)' \
      "$1/.config/hypr/" "$OMARCHY_GESTURES"; then printf 'ok\t%s\n' "workspace gestures configured"
  else printf 'bad\t%s\n' "no hl.gesture line for workspaces in ~/.config/hypr: Update VM (omacvm apply)"; fi
}
OMARCHY_GESTURES=/usr/share/omarchy/default/hypr/gestures.lua
# dmabuf_alpha_line ANSWER PIECE HYPR-START USER-FILE: the "transparent panels" line
# (#630), "status<TAB>detail". Hyprland 0.57 turns quirks:skip_non_kms_dmabuf_formats on;
# on virtio-gpu apps then get no buffer format with alpha, and the shell's panels,
# notifications and the Omarchy menu black out the screen around them. omacvm_vm.lua
# turns it off. Hyprland builds its format table at its start (a reload that changes the
# option may not rebuild it), so false alone is no proof: OmacVM's setting counts from
# the first Hyprland start after the file was written. ANSWER: `hyprctl getoption
# quirks:skip_non_kms_dmabuf_formats` (bool from 0.56, int before; "set" = a config set
# it); PIECE: omacvm_vm.lua's mtime when hyprland.lua requires it, else empty; HYPR-START:
# the running Hyprland's start (epoch seconds, from `hyprctl instances`); USER-FILE: the
# user's Hyprland file that names the key, else empty. Status human = a warning only a
# person can clear (log out and in). src/tests/dmabuf-alpha.sh.
dmabuf_alpha_line() {
  local v set what="quirks:skip_non_kms_dmabuf_formats"
  v=$(sed -nE 's/^(bool|int): *//p' <<<"$1" | head -1)
  set=$(sed -nE 's/^set: *//p' <<<"$1" | head -1)
  local black="the shell's panels, notifications and the Omarchy menu black out the screen around them (no buffer format with alpha on virtio-gpu, #630)"
  case $v in
    true|1)
      if [[ -n $4 ]]; then printf 'human\t%s\n' "Hyprland's $what is on, and ~/.config/hypr/$4 sets it: $black; take it out, then log out and in"
      else printf 'warn\t%s\n' "Hyprland's $what is on (Hyprland 0.57's default): $black; Update VM (omacvm apply), then log out and in"; fi ;;
    false|0)
      if [[ $set != true && $set != 1 ]]; then printf 'ok\t%s\n' "apps get buffer formats with alpha ($what off: this Hyprland's default)"
      elif [[ -n $4 ]]; then printf 'ok\t%s\n' "apps get buffer formats with alpha ($what off in ~/.config/hypr/$4, from the login after it was set)"
      elif [[ -z $2 ]]; then printf 'warn\t%s\n' "$what was turned off while Hyprland ran (not in a config file): it counts only from Hyprland's start, so $black until then; Update VM (omacvm apply), then log out and in"
      elif [[ -z $3 ]]; then printf 'skip\t%s\n' "the running Hyprland's start time is unknown"
      elif (( $3 > $2 )); then printf 'ok\t%s\n' "apps get buffer formats with alpha (OmacVM turns Hyprland 0.57's $what off: omacvm_vm.lua)"
      else printf 'human\t%s\n' "OmacVM turned Hyprland's $what off after this login; Hyprland applies it only at its start (hyprctl getoption says false already), so $black until you log out and in"; fi ;;
    *) printf 'skip\t%s\n' "no answer from Hyprland about $what" ;;
  esac
}
hy=$H/.config/hypr; piece=""; hstart=""; ufile=""
if [[ -f $hy/omacvm_vm.lua ]] && grep -qxF 'require("hypr.omacvm_vm")' "$hy/hyprland.lua" 2>/dev/null; then
  piece=$(stat -c %Y "$hy/omacvm_vm.lua" 2>/dev/null)
fi
# Hyprland's start: the time in its instance signature (the clock, like the file's
# mtime). Not now minus ps's etimes: etimes counts the VM's uptime, which stands still
# while the Mac sleeps, and the VM's clock is set to the Mac's after waking. No time: skip.
hp=$(pgrep -n -u "$U" -x Hyprland)
if [[ $hp =~ ^[0-9]+$ ]]; then
  hstart=$(as_user hyprctl instances -j 2>/dev/null | jq -r --argjson p "$hp" '.[] | select(.pid == $p) | .time' 2>/dev/null | head -1)
  [[ $hstart =~ ^[0-9]+$ ]] || hstart=""
fi
for f in hyprland looknfeel input bindings autostart envs monitors monitor_workspaces; do
  if [[ -f $hy/$f.lua ]] && sed 's/--.*$//' "$hy/$f.lua" | grep -qF skip_non_kms_dmabuf_formats; then ufile=$f.lua; break; fi
done
IFS=$'\t' read -r ds dt < <(dmabuf_alpha_line "$(as_user hyprctl getoption quirks:skip_non_kms_dmabuf_formats 2>/dev/null)" "$piece" "$hstart" "$ufile")
case $ds in
  ok) ok "transparent panels" "$dt" ;;
  warn) warn "transparent panels" "$dt" ;;
  human) warn "transparent panels" "$dt" human ;;
  *) skip "transparent panels" "$dt" ;;
esac
mon=$(as_user hyprctl monitors -j 2>/dev/null | jq -r 'max_by(.width * .height) | "\(.width)x\(.height)@\(.refreshRate | round) scale \(.scale)"' 2>/dev/null)
if [[ -z $mon ]]; then bad "display" "no monitor from hyprctl"
elif [[ $mon == 1160x768* ]]; then bad "display" "$mon: still the firmware mode (monitors.lua not applied)"
else ok "display" "$mon"; fi
bg=$H/.local/state/omarchy/current/background
if [[ -L $bg && ! -e $bg ]]; then bad "desktop background" "$(readlink "$bg") is missing: omacvm apply, then log in again"; fi
# Omarchy's default keyring: without one Chromium asks for a keyring password.
# The one gnome-keyring takes: named in "default", else "login" (as
# default-keyring.sh; the Mac sends this file alone, over SSH).
kd=$H/.local/share/keyrings; kr=login
[[ -s $kd/default ]] && kr=$(head -1 "$kd/default")
if [[ $kr =~ ^[A-Za-z0-9_.-]+$ && -f $kd/$kr.keyring ]]; then ok "keyring" "$kr (default)"
elif compgen -G "$kd/*.keyring" >/dev/null; then
  bad "keyring" "none is the default: apps like Chromium ask for a keyring password (pick one in Passwords and Keys)" human
else bad "keyring" "none: Chromium asks for a keyring password at its first start; omacvm apply makes Omarchy's default keyring"; fi
# Google Chrome 154 and older on a Mac with SME: chrome_sme_line VERSION FEATURES
# prints "status<TAB>detail" (nothing without a version: no Chrome). VERSION is
# Chrome's --version, FEATURES /proc/cpuinfo's Features line. Chrome 154 and
# older (Chromium 138-154) run libyuv's SME code built for Armv9-A, which starts
# with an SVE instruction (cntd). Apple M4 and newer have SME but no SVE, and the
# VM sees SME (OmacVM.app's QEMU 11), so Chrome's tab dies of SIGILL on every
# video it decodes on the CPU. Fixed in Chrome 155 (libyuv fab11704).
# src/tests/chrome-sme.sh.
chrome_sme_line() {
  local v
  v=$(sed -n 's/^Google Chrome \([0-9][0-9]*\.[0-9.]*\).*/\1/p' <<<"$1" | head -1)
  [[ -n $v ]] || return 0
  if (( ${v%%.*} <= 154 )) && [[ " $2 " == *" sme "* ]]; then
    printf 'warn\t%s\n' "Google Chrome $v crashes on videos it decodes on the CPU on this Mac: update Chrome (155 or newer)"
  else printf 'ok\t%s\n' "$v"; fi
}
gcv=""
for c in google-chrome-stable google-chrome /opt/google/chrome/google-chrome; do
  if command -v "$c" >/dev/null; then gcv=$(timeout 10 "$c" --version 2>/dev/null); break; fi
done
IFS=$'\t' read -r gs gt < <(chrome_sme_line "$gcv" "$(grep -m1 '^Features' /proc/cpuinfo 2>/dev/null)")
case $gs in
  ok) ok "Google Chrome" "$gt" ;;
  warn) warn "Google Chrome" "$gt" human ;;
esac
if [[ $TYPE == app ]]; then
  # Which UEFI firmware OmacVM.app started the VM with (SMBIOS BIOS version).
  fw=$(cat /sys/class/dmi/id/bios_version 2>/dev/null)
  if [[ $fw == *-omacvm ]]; then ok "firmware" "$fw (Omarchy boot logo)"
  else skip "firmware" "${fw:-unknown}: QEMU's own (TianoCore logo), from an older OmacVM.app or OMACVM_FIRMWARE=qemu"; fi
fi
# The Mac's proxy from the build (#122): what a login on this network gets (#232).
if [[ -f /etc/environment.d/90-omacvm-proxy.conf ]] &&
   [[ $(head -1 /etc/environment.d/90-omacvm-proxy.conf) == "# The Mac's proxy when this VM was built (OmacVM"* ]]; then
  bad "the Mac's proxy" "fixed to the build's network in environment.d: omacvm apply makes it follow the network"
elif [[ -s /etc/omacvm/proxy.env && -x /usr/local/bin/omacvm-proxy-env ]]; then
  px_err=$(mktemp); px=$(/usr/local/bin/omacvm-proxy-env 2>"$px_err" | sed -nE 's|//[^/@]*@|//***@|; s/^(http|https|all)_proxy=/\1 /p' | paste -sd, - | sed 's/,/, /g')
  if [[ -n $px ]]; then ok "the Mac's proxy" "$px (at each login, for the network the VM is on)"
  else skip "the Mac's proxy" "none on this network: $(sed -n '1s/^omacvm-proxy-env: //p' "$px_err")"; fi
  rm -f "$px_err"
fi

section "The Mac in the bar (Bridge)"
FEATURE=bridge
if [[ $BRIDGE == on ]]; then
  if [[ -s $H/.config/omacvm-bridge/token ]]; then ok "token" "~/.config/omacvm-bridge/token"
  else bad "token" "missing: run omacvm apply on the Mac"; fi
  state=$(as_user omacvm-bridge state 2>/dev/null)
  if jq -e .power >/dev/null 2>&1 <<<"$state"; then
    if jq -e .location_authorized <<<"$state" >/dev/null; then
      ok "Wi-Fi" "$(jq -r 'if .connected then "\(.ssid), \(.rssi) dBm" elif .power then "on, not connected" else "off" end' <<<"$state")"
    else bad "Wi-Fi" "Location Services not granted to OmacVM Bridge on the Mac (no network names)" human; fi
    if jq -e .can_share <<<"$state" >/dev/null; then ok "Wi-Fi password sharing" "QR card can ask the Mac"
    else skip "Wi-Fi password sharing" "not on a shareable network"; fi
  else bad "Wi-Fi" "the Bridge does not answer at $HOST:47831 (or did not prove it is OmacVM's Bridge: omacvm update$(restart_hint port))"; fi
  audio=$(as_user omacvm-bridge audio 2>/dev/null)
  if jq -e .devices >/dev/null 2>&1 <<<"$audio"; then
    ok "audio" "$(jq -r '(.devices[] | select(.default_output) | .name) // "no output"' <<<"$audio" | head -1)"
  else bad "audio" "no answer from the Bridge"; fi
  disp=$(as_user omacvm-bridge display 2>/dev/null)
  if jq -e .night_shift >/dev/null 2>&1 <<<"$disp"; then
    ok "Night Shift / True Tone" "$(jq -r '"night shift \(if .night_shift.enabled then "on" else "off" end), true tone \(if .true_tone.enabled then "on" else "off" end)"' <<<"$disp")"
  else bad "Night Shift / True Tone" "no answer from the Bridge"; fi
  if as_user bash -c 'timeout 4 omacvm-bridge events 2>/dev/null | grep -m1 -q "^event:"'; then ok "live updates" "event stream"
  else bad "live updates" "no events from the Bridge"; fi
  # The widgets and the OSD share one stream (omacvm-bridge-events); a second
  # connection can be a request in flight.
  n=$(ss -Htn state established "dst $HOST:47831" | wc -l)
  if ! user_active omacvm-bridge-events.socket; then bad "shared event stream" "omacvm-bridge-events.socket not active (omacvm apply)"
  elif (( n <= 2 )); then ok "shared event stream" "$n connection(s) to the Mac"
  else bad "shared event stream" "$n connections to the Mac (widgets from before it: log out and in)"; fi
  if user_active omacvm-bridge-osd.service; then ok "media keys OSD" "omacvm-bridge-osd"
  else bad "media keys OSD" "omacvm-bridge-osd.service not running"; fi
  # The VM's time zone follows the Mac's (omacvm-timezone); one set by hand is kept.
  read -r tzm tzv tzmac < <(/usr/local/bin/omacvm-timezone --status 2>/dev/null || echo "none - -")
  if [[ ! -x /usr/local/bin/omacvm-timezone ]]; then bad "time zone" "omacvm-timezone missing (omacvm apply)"
  elif ! systemctl is-active -q omacvm-timezone; then bad "time zone" "omacvm-timezone.service not running (omacvm apply)"
  elif [[ $tzm == follows ]]; then ok "time zone" "$tzv, the Mac's"
  elif [[ $tzm == by-hand ]]; then ok "time zone" "$tzv, set in the VM (the Mac's is $tzmac; set the Mac's and it follows again)"
  elif [[ $tzm == waiting ]]; then bad "time zone" "could not set $tzmac (journalctl -u omacvm-timezone)"
  else skip "time zone" "no zone from the Mac yet (an older Bridge: omacvm update on the Mac)"; fi
  # Omarchy's brightness commands reach the external Mac display an output is on.
  FEATURE=external-brightness
  if [[ $EXT_BRIGHTNESS != on ]]; then skip "external brightness" "off (omacvm enable external-brightness)"
  elif ! grep -qs '^# omacvm-ddcutil' /usr/local/bin/ddcutil; then bad "external brightness" "/usr/local/bin/ddcutil is not OmacVM's (omacvm apply)"
  elif ex=$(as_user omacvm-bridge external 2>/dev/null) && jq -e .displays >/dev/null 2>&1 <<<"$ex"; then
    ok "external brightness" "$(jq -r 'if (.enabled | not) then "off on the Mac (the Bridge'"'"'s config.json)"
      elif (.displays | length) == 0 then "no external display on the Mac now"
      else [.displays[] | "\(.name): \(if .method == "ddc" then "DDC/CI" elif .method == "apple" then "its own control" else "not settable" end)"] | join(", ") end' <<<"$ex")"
  else bad "external brightness" "the Bridge does not answer /display/external (an older Bridge: omacvm update on the Mac)"; fi
  # The Apple logo's light: omacvm-logo asks the Mac's Bridge which mode plays.
  FEATURE=logo-light
  if [[ $LOGO_LIGHT != on ]]; then skip "logo light" "off (omacvm enable logo-light)"
  elif [[ ! -x /usr/local/bin/omacvm-logo ]]; then bad "logo light" "/usr/local/bin/omacvm-logo is missing (omacvm apply)"
  else
    lm=$(as_user omacvm-logo 2>&1); lrc=$?
    case $lrc in
      0) ok "logo light" "plays $lm (omacvm-logo)" ;;
      3) skip "logo light" "${lm#omacvm-logo: }" ;;
      *) bad "logo light" "${lm#omacvm-logo: }" ;;
    esac
  fi
  # Touch ID (ADR 0041): the keys, the PAM lines and the polkit rule. The
  # Mac's side shows only with a finger, so not asked here.
  FEATURE=touch-id
  if [[ $TOUCH_ID != on ]]; then skip "Touch ID" "off (omacvm enable touch-id)"
  elif [[ ! -s /etc/omacvm/touchid-key ]]; then bad "Touch ID" "no key in the VM (omacvm apply on the Mac, with the VM by name and without --no-token)"
  elif ! grep -qs 'pam_exec.so .*omacvm-touchid' /etc/pam.d/sudo; then bad "Touch ID" "not in /etc/pam.d/sudo (omacvm apply)"
  elif ! grep -qs 'pam_exec.so .*omacvm-touchid' /etc/pam.d/polkit-1; then bad "Touch ID" "not in /etc/pam.d/polkit-1 (omacvm apply)"
  elif [[ ! -f /etc/polkit-1/rules.d/00-omacvm-touchid.rules || ! -x /usr/lib/omacvm/omacvm-touchid-note ]]; then bad "Touch ID" "the polkit rule is missing (omacvm apply)"
  elif [[ $TYPE == app && ! -e /dev/virtio-ports/org.omacvm.auth ]]; then
    # Turned on while the VM runs: OmacVM.app adds the port at the start. Not a fault.
    skip "Touch ID" "on from the VM's next start: shut it down, then start it again (OmacVM.app adds its Touch ID port at the start)" human
  else ok "Touch ID" "sudo and polkit ask the Mac first; the password keeps working"; fi
  # How the last request went (the PAM client's journal line; never the command).
  if [[ $TOUCH_ID == on ]]; then
    tj=$(journalctl -t omacvm-touchid -n 1 -o short-iso --no-pager -q 2>/dev/null | tail -1)
    tw=$(sed -n 's/^[^ ]* [^ ]* omacvm-touchid[^:]*: //p' <<<"$tj"); tt=${tj:11:5}
    if [[ -z $tw ]]; then skip "Touch ID last request" "none yet: try sudo -v in a terminal"
    elif [[ $tw == *": Touch ID yes" ]]; then ok "Touch ID last request" "$tt: ${tw%%:*}, Touch ID yes"
    else skip "Touch ID last request" "$tt: ${tw}"; fi
  fi
  # The Mac's Touch ID panel draws in the Omarchy theme this VM sends (omacvm-touchid-theme).
  if [[ $TOUCH_ID == on ]]; then
    if ! user_active omacvm-touchid-theme.path; then bad "Touch ID panel theme" "the watcher (omacvm-touchid-theme.path) stopped: omacvm apply starts it again"
    elif [[ ! -s $H/.config/omacvm-bridge/vm-key ]]; then skip "Touch ID panel theme" "no control centre key in this VM: the Mac's panel stays Tokyo Night (omacvm apply with the VM by name)"
    elif [[ -s $H/.local/state/omacvm/touchid-theme-sent ]]; then ok "Touch ID panel theme" "the Mac's panel uses this Omarchy theme"
    else bad "Touch ID panel theme" "not sent to the Mac yet (journalctl --user -u omacvm-touchid-theme)"; fi
    # Apps that ask polkit only with their own switch on (1Password): a hint, never a fault.
    while IFS=$'\t' read -r _ st title text; do
      [[ -n $title ]] || continue
      if [[ $st == on ]]; then ok "$title" "$text"; else skip "$title" "$text" human; fi
    done < <(sudo -u "$U" env HOME="$H" /usr/lib/omacvm/omacvm-touchid-apps 2>/dev/null)
  fi
  FEATURE=bridge
  # Right after the first login omacvm-plugins may still be enabling the widgets.
  for _ in $(seq 60); do
    [[ -s $H/.local/state/omacvm/pending-plugins &&
       $(systemctl --user -M "$U@" show -p ActiveState --value omacvm-plugins.service 2>/dev/null) == activating ]] || break
    sleep 1
  done
  layout=$(jq -r '[.bar.layout[]?[]?.id] | join(" ")' "$H/.config/omarchy/shell.json" 2>/dev/null)
  bt=$(as_user omacvm-bridge bluetooth 2>/dev/null)
  if jq -e .devices >/dev/null 2>&1 <<<"$bt"; then
    ok "Bluetooth" "$(jq -r '"\(if .power then "on" else "off" end), \([.devices[] | select(.connected)] | length) of \(.devices | length) devices connected"' <<<"$bt")"
  else bad "Bluetooth" "no answer from the Bridge"; fi
  for w in omacvm.bluetooth omacvm.wifi omacvm.audio omacvm.nightshift; do
    if [[ " $layout " == *" $w "* ]]; then ok "bar: $w" "in the bar"
    elif [[ -s $H/.local/state/omacvm/pending-plugins ]]; then bad "bar: $w" "queued, not enabled yet ($(queued_when))"
    else bad "bar: $w" "not in the bar"; fi
  done
  for w in omarchy.bluetooth omarchy.network omarchy.audio; do
    [[ " $layout " == *" $w "* ]] && bad "bar: $w" "the stock widget is back next to OmacVM's"
  done
  if jq -e '.plugins[]? | select(.id == "omacvm.wifiqr")' "$H/.config/omarchy/shell.json" >/dev/null 2>&1; then ok "Wi-Fi QR card" "omacvm.wifiqr"
  else bad "Wi-Fi QR card" "omacvm.wifiqr not enabled"; fi
  qs=$(pgrep -u "$U" -f '(^|/)(quickshell|qs) (.* )?-p [^ ]+/shell( |$)' | head -n 1)
  qpath=-; [[ -n $qs ]] && qpath=$(tr '\0' '\n' < "/proc/$qs/environ" 2>/dev/null | sed -n 's/^PATH=//p')
  nightlight_line "$qpath" "$(as_user hyprctl -j binds 2>/dev/null)"
  if jq -e '[.bar.layout[]?[]? | select(.id == "omarchy.indicators") | (.items // ["NightLight"]) | index("NightLight")] | all(. == null)' "$H/.config/omarchy/shell.json" >/dev/null 2>&1 && ! pgrep -x hyprsunset >/dev/null; then
    ok "one night light" "the Mac's Night Shift; Omarchy's own is off"
  else bad "one night light" "Omarchy's night light (hyprsunset) is still reachable or running: omacvm apply"; fi
  FEATURE=wallpaper
  if [[ $WALLPAPER == on ]]; then
    if user_active omacvm-wallpaper.path; then ok "wallpaper" "follows the Omarchy theme"
    else bad "wallpaper" "the watcher (omacvm-wallpaper.path) stopped: omacvm apply starts it again"; fi
  elif user_active omacvm-wallpaper.path || user_active omacvm-wallpaper.service; then
    bad "wallpaper" "off, but its watcher runs: omacvm apply"
  else skip "wallpaper" "off (chosen at setup)"; fi
elif user_active omacvm-bridge-events.socket || user_active omacvm-bridge-osd.service || pgrep -u "$U" -f /usr/local/bin/omacvm-bridge >/dev/null; then
  bad "Bridge" "off, but its services run and talk to the Mac: omacvm apply"
else skip "Bridge" "off (chosen at setup): Omarchy's own Wi-Fi and audio widgets"; fi

section "Camera and microphone"
FEATURE=camera
if [[ $CAMERA == on ]]; then
  campkg=$(missing_pkgs dkms v4l2loopback-dkms)
  if [[ $(cat /sys/class/video4linux/video42/name 2>/dev/null) == "Mac Camera" ]]; then ok "camera device" "/dev/video42, Mac Camera"
  elif [[ -n $campkg ]]; then bad "camera device" "no /dev/video42: $campkg"
  else bad "camera device" "no /dev/video42 (v4l2loopback not loaded: after a kernel update reboot, then r on this row, omacvm apply on the Mac)"; fi
  if user_active omacvm-camera.service; then ok "camera service" "omacvm-camera, asks the Mac only while an app reads"
  elif [[ -n $campkg ]]; then bad "camera service" "not set up: $campkg"
  else bad "camera service" "omacvm-camera.service not running: omacvm apply"; fi
  cs=$(as_user /usr/local/bin/omacvm-camera --status 2>/dev/null)
  if jq -e .port <<<"$cs" >/dev/null 2>&1; then ok "camera from the Mac" "OmacVM.app's camera port"
  else bad "camera from the Mac" "no camera port: start the VM from an OmacVM.app with the camera (omacvm update$(restart_hint))"; fi
elif user_active omacvm-camera.service; then bad "camera" "off, but omacvm-camera runs and asks the Mac: omacvm apply"
else skip "camera" "off (chosen at setup)"; fi
FEATURE=""
mic=$(as_user pactl list short sources 2>/dev/null | awk '$2 !~ /\.monitor$/ { print $2; exit }')
if [[ -n $mic ]]; then ok "microphone" "$mic"
else bad "microphone" "PipeWire has no input: no sound card in the VM? (shut it down and start it again)"; fi
# PipeWire's sound threads run real-time (RTKit, install.sh); at normal
# priority the sound breaks whenever the VM is busy.
pw=$(pgrep -u "$U" -x pipewire | head -1)
if [[ -z $pw ]]; then skip "sound priority" "PipeWire is not running"
elif ps -L -o cls=,comm= -p "$pw" | awk '$2 ~ /^data-loop/ && ($1 == "RR" || $1 == "FF") { f = 1 } END { exit !f }'; then
  ok "sound priority" "real-time (PipeWire's data loop)"
else bad "sound priority" "PipeWire runs at normal priority, so the sound breaks when the VM is busy: omacvm apply, then systemctl --user restart pipewire pipewire-pulse wireplumber"; fi

section "The Mac's battery"
FEATURE=battery
if [[ $BATTERY == on ]]; then
  if [[ -w /sys/devices/platform/omacvm-battery/state ]]; then
    ok "battery module" "omacvm_battery $(cat /sys/module/omacvm_battery/version 2>/dev/null) loaded"
  else bad "battery module" "not loaded on $(uname -r) (reboot after omacvm apply; log /var/lib/omacvm/battery-build.log)"; fi
  # Every kernel that boots must have it (DKMS builds it with each kernel's headers).
  for k in /usr/lib/modules/*; do k=${k##*/}
    [[ -d /usr/lib/modules/$k/kernel ]] || continue
    if dkms status -k "$k" omacvm-battery 2>/dev/null | grep -q installed; then ok "battery: kernel $k" "module built (DKMS)"
    elif [[ ! -f /usr/lib/modules/$k/build/Makefile ]]; then bad "battery: kernel $k" "no headers to build the module with: omarchy update, reboot, omacvm apply"
    else bad "battery: kernel $k" "module not built (omacvm apply; log /var/lib/omacvm/battery-build.log)"; fi
  done
  # Right after a boot the agent (and its first snapshot) may need a moment.
  for _ in $(seq 15); do systemctl is-active -q omacvm-battery && break; sleep 1; done
  for _ in $(seq 5); do [[ -d /sys/class/power_supply/BAT0 ]] && break; sleep 1; done
  if systemctl is-active -q omacvm-battery; then ok "battery agent" "omacvm-battery feeds it the Mac's"
  else bad "battery agent" "omacvm-battery.service not running ($(journalctl -u omacvm-battery -n1 -o cat 2>/dev/null | sed 's/^omacvm-battery: //'))"; fi
  up=$(upower -i /org/freedesktop/UPower/devices/battery_BAT0 2>/dev/null)
  pct=$(awk '/percentage:/ { print $2; exit }' <<<"$up"); st=$(awk '/state:/ { print $2; exit }' <<<"$up")
  if [[ -n $pct ]]; then ok "battery in UPower" "BAT0 $pct, $st"
  elif [[ -d /sys/class/power_supply/ADP0 ]]; then bad "battery in UPower" "no BAT0 yet: the Mac sent no battery (a Mac without one, or the Mac's side is older: omacvm update$(restart_hint))"
  else bad "battery in UPower" "no BAT0$(restart_hint)"; fi
  # Watts and time left need the Mac's current (module 1.1.0, Mac side 3.0.6):
  # without it UPower guesses watts from charge steps, and the guess is noise.
  if [[ $st == charging || $st == discharging ]]; then
    if w=$(cat /sys/class/power_supply/BAT0/power_now 2>/dev/null); then
      ok "battery watts" "$(awk -v w="$w" 'BEGIN { printf "%.1f W", w / 1000000 }') $st (the Mac's)"
    elif [[ -e /sys/class/power_supply/BAT0/power_now ]]; then
      # Not a restart matter: the Mac's side is older than 3.0.6.
      if [[ $TYPE == app ]]; then bad "battery watts" "OmacVM.app sends no current: update the app"
      else bad "battery watts" "the Bridge sends no current: omacvm update on the Mac"; fi
    else bad "battery watts" "the module is older than 1.1.0: omacvm apply, or reboot"; fi
  fi
  if jq -e '[.bar.layout[]?[]?.id] | index("omarchy.power")' "$H/.config/omarchy/shell.json" >/dev/null 2>&1; then
    ok "battery in the bar" "Omarchy's power widget (shows while BAT0 is there)"
  else skip "battery in the bar" "Omarchy's power widget is not in the bar (Omarchy's bar settings add it)"; fi
  if grep -qs '^CriticalPowerAction=Ignore' /etc/UPower/UPower.conf.d/90-omacvm-battery.conf; then ok "low battery" "the VM never suspends for it"
  else bad "low battery" "UPower may suspend or power off the VM: omacvm apply"; fi
elif systemctl is-active -q omacvm-battery; then bad "battery" "off, but omacvm-battery runs and asks the Mac: omacvm apply"
else skip "battery" "off (omacvm enable battery, on a MacBook)"; fi

section "Trackpad and keyboard"
FEATURE=gestures
if [[ $GESTURES == on ]]; then
  if systemctl is-active -q omacvm-gestures; then
    if connected_to "$HOST" 47830; then ok "gestures" "connected to the Mac"
    else bad "gestures" "service runs but is not connected to $HOST:47830$(restart_hint port)"; fi
  else bad "gestures" "omacvm-gestures.service not running"; fi
elif systemctl is-active -q omacvm-gestures; then
  bad "gestures" "off, but omacvm-gestures.service runs and talks to the Mac: omacvm apply"
fi
FEATURE=gestures
if [[ $GESTURES == on ]]; then
  check "virtual trackpad" "Magic Trackpad (OmacVM)" ev_device "Apple Inc. Magic Trackpad (OmacVM)"
  IFS=$'\t' read -r ts tt < <(swipes_line "$H" /usr/local/bin/omacvm-gestures)
  case $ts in ok) ok "workspace swipes" "$tt" ;; warn) warn "workspace swipes" "$tt" ;; *) bad "workspace swipes" "$tt" ;; esac
  IFS=$'\t' read -r ts tt < <(taps_line "$H/.config/hypr")
  case $ts in ok) ok "trackpad taps" "$tt" ;; warn) warn "trackpad taps" "$tt" ;; *) bad "trackpad taps" "$tt" ;; esac
else skip "trackpad gestures" "off (chosen at setup): macOS keeps its swipes"; fi
FEATURE=scroll-momentum
if [[ $GLIDE == on && $GESTURES == on ]]; then
  pid=$(systemctl show -p MainPID --value omacvm-gestures 2>/dev/null)
  # same rule as the daemon: the new key wins, a VM not yet updated may only have the old glide key
  denv=$( [[ -n $pid && $pid != 0 ]] && tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null)
  dsm=$(sed -n 's/^OMACVM_FEATURE_scroll_momentum=//p' <<<"$denv"); dgl=$(sed -n 's/^OMACVM_FEATURE_glide=//p' <<<"$denv")
  if [[ ${dsm:-${dgl:-off}} == on ]]; then
    ok "scroll momentum" "two-finger scrolling from the Mac (experimental)"
  else bad "scroll momentum" "chosen, but the daemon runs without it: systemctl restart omacvm-gestures"; fi
  if [[ -f $H/.config/hypr/omacvm_glide.lua ]] && grep -qxF 'require("hypr.omacvm_glide")' "$H/.config/hypr/hyprland.lua"; then
    ok "scroll settings" "omacvm_glide.lua"
  else bad "scroll settings" "omacvm_glide.lua missing or not loaded from hyprland.lua (omacvm enable scroll-momentum)"; fi
else skip "scroll momentum" "off (omacvm enable scroll-momentum turns it on: trackpads only)"; fi
# Mission Control (mission-control, the Mac Mission Control plugin): in place,
# enabled, its Hyprland half loaded; fails when windows stay hidden or the
# overview stays on screen while the overview is closed or its shell does
# not answer (the repair: omacvm apply --reinstall mission-control).
FEATURE=mission-control
mc=$(/usr/local/share/omacvm/missioncontrol/guest/install.sh "$U" --status "${OMACVM_FEATURE_mission_control:-off}" 2>/dev/null | tail -n 1)
case ${mc%% *} in
  ok) ok "Mission Control" "${mc#* }" ;;
  warn) warn "Mission Control" "${mc#* }" ;;
  fail) bad "Mission Control" "${mc#* }" ;;
  human) skip "Mission Control" "${mc#* }" human ;;
  skip) skip "Mission Control" "${mc#* }" ;;
  *) [[ ${OMACVM_FEATURE_mission_control:-off} == on ]] && bad "Mission Control" "its check did not answer: omacvm apply" ||
       skip "Mission Control" "off (omacvm enable mission-control)" ;;
esac
# Fewer animations (fewer-animations, experimental): OmacVM's own Hyprland
# file and the line that requires it, exactly while the feature is on
# (animations/guest/install.sh).
FEATURE=fewer-animations
fa=$(/usr/local/share/omacvm/animations/guest/install.sh "$U" --status 2>/dev/null | tail -n 1)
case ${OMACVM_FEATURE_fewer_animations:-off}/$fa in
  on/on) ok "Fewer animations" "borders change colour at once (experimental)" ;;
  on/none) bad "Fewer animations" "on, but this VM has no Hyprland Lua config (~/.config/hypr/hyprland.lua)" ;;
  on/*) bad "Fewer animations" "on, but OmacVM's border setting is not in place: omacvm apply" ;;
  off/on|off/partial) bad "Fewer animations" "off, but OmacVM's border setting is still there: omacvm apply" ;;
  *) skip "Fewer animations" "off (experimental: omacvm enable fewer-animations)" ;;
esac
FEATURE=""
if [[ $GESTURES == on ]]; then
  check "Cmd as Super" "OmacVM keyboard (Mac shortcuts)" ev_device "OmacVM keyboard (Mac shortcuts)"
else skip "Cmd as Super" "comes with trackpad gestures, which are off (omacvm enable gestures)"; fi
check "Cmd+V paste" "Universal paste binding" grep -qs '"Universal paste"' "$H/.config/hypr/bindings.lua"
[[ $TYPE != app ]] || check "globe key binding" "XF86Launch3: Omarchy's emoji picker" grep -qs '"Emojis (Mac globe key)"' "$H/.config/hypr/bindings.lua"
kb=$(as_user hyprctl getoption input:kb_layout -j 2>/dev/null | jq -r '.str // empty' 2>/dev/null)
if [[ -n $kb ]]; then ok "keyboard layout" "$kb"; else bad "keyboard layout" "no layout from Hyprland"; fi

# media_line PORT(1/0) RUNNING(1/0) STATUS: the "media controls" line (AirPods and
# media controls, OmacVM.app's switch) as "ok|warn|fail|skip<TAB>detail", from whether
# the org.omacvm.media port is there, whether omacvm-media runs, and its status
# JSON (omacvm-media status: mac on|off|silent, player, state, error; no titles).
media_line() {
  local err
  if [[ $1 != 1 ]]; then printf 'skip\t%s\n' "no media port: an OmacVM.app from before AirPods and media controls"; return; fi
  err=$(jq -r '.error // ""' <<<"$3" 2>/dev/null)
  if [[ $2 != 1 ]]; then printf 'fail\t%s\n' "omacvm-media.service not running${err:+ ($err)}: omacvm apply"; return; fi
  # A player that did not take the last command (it hung, it went away): works, but say it.
  if [[ -n $err ]]; then printf 'warn\t%s\n' "the last command failed: $err (journalctl --user -u omacvm-media)"; return; fi
  case $(jq -r '.mac // ""' <<<"$3" 2>/dev/null) in
    on) printf 'ok\t%s\n' "$(jq -r 'if (.state // "") == "" or .state == "none" then "on: nothing plays now" else "on: \(.player) \(.state)" end' <<<"$3" 2>/dev/null)" ;;
    off) printf 'ok\t%s\n' "off (the app's switch AirPods and media controls)" ;;
    *) printf 'ok\t%s\n' "waiting for the app to answer" ;;
  esac
}

# The "Graphics driver" line: whether OmacVM's virtio-gpu driver is built for
# this kernel with all its patches, from omacvm-virtio-gpu-build --status. A
# new VM gets Arch Linux ARM's newest kernel, and on one the patches do not fit
# yet the stock driver runs: that warns, also while no switch asks for the
# driver. Not built yet or no headers is a skip. "STATUS<TAB>DETAIL".
# src/tests/driver-check.sh.
driver_line() {   # THE BUILDER'S STATUS LINE
  case ${1%%this start: *} in
    "") printf 'skip\t%s\n' "omacvm-virtio-gpu-build does not answer (Update VM)" ;;
    *"build failed: "*) printf 'warn\t%s\n' "$1: a kernel without it has no 10-bit colour, pointer layer or HDR recordings. Update VM tries again; a new kernel can need a newer OmacVM" ;;
    *" without "*) printf 'warn\t%s\n' "$1: a new kernel can need a newer OmacVM for what is left out" ;;
    *"not built for "*|*"out of date for "*) printf 'skip\t%s\n' "$1" ;;
    *) printf 'ok\t%s\n' "$1" ;;
  esac
}
# The "Changed parts" line: whether the compositor's damage reaches QEMU (Linux
# 7.4's fix: the kernel's own, or OmacVM's driver with it). Without it every
# frame goes to the Mac whole and the Mac's "Copy only what changed" (partial
# present, on by default) and "Draw only what changed" (tiles) have nothing to
# work with. From the build's "damage" file (ours, kernel, unknown; none = no
# build or left out), the loader's word and whether this start asked for it
# (omacvm.damage=1: one of those switches on, not in GPU safe mode). Only a
# build with the fix that did not load warns; no build yet (Update VM makes
# it), a stamp out of date after a kernel update or a build without the fix
# is a skip with the reason: whole frames, as before. "STATUS<TAB>DETAIL".
# src/tests/damage-check.sh.
damage_line() {   # BUILD-DAMAGE LOADER-WORD ASKED(1/0)
  local d=$1 st=$2 asked=${3:-0}
  if [[ $d == kernel ]]; then
    printf 'ok\t%s\n' "this kernel keeps the compositor's damage itself (Linux 7.4 or newer): the Mac can redraw only what changed"
  elif [[ $d == ours && $st == omacvm* && $st != *"without damage_clips"* ]]; then
    printf 'ok\t%s\n' "OmacVM's driver (Linux 7.4's damage fix) tells the Mac what changed in each frame"
  elif [[ $asked != 1 ]]; then
    printf 'skip\t%s\n' "not asked (Copy only what changed and Draw only what changed are off): the stock driver of a kernel before 7.4 sends every frame whole"
  elif [[ $st == "stock not built for"* || $st == "stock stamp out of date"* ]]; then
    printf 'skip\t%s\n' "OmacVM's driver is not built for this kernel yet (${st#stock }; Update VM builds it, needs internet once): every frame goes to the Mac whole until then"
  elif [[ $d == ours ]]; then
    printf 'warn\t%s\n' "OmacVM's driver with the damage fix is built but did not load (${st:-no word from omacvm-virtio-gpu-load}; omacvm-virtio-gpu-build --status): every frame goes to the Mac whole"
  else
    printf 'skip\t%s\n' "OmacVM's driver for this kernel has no damage fix (${st:-no word from omacvm-virtio-gpu-load}; omacvm-virtio-gpu-build --status says why): every frame goes to the Mac whole"
  fi
}
# hdr_copy_note ANSWER: the HDR line's part about Hyprland's SDR copy of each frame for
# screen sharing; ANSWER is `hyprctl getoption render:keep_unmodified_copy`. omacvm_app.lua
# sets 0: a copy only while something captures. 2 (or an older Hyprland without the
# option) is Hyprland's own default.
hdr_copy_note() {
  case $(sed -n 's/^int: //p' <<<"$1" | head -1) in
    0) echo "; SDR copy only while capturing" ;;
    1) echo "; an SDR copy of every frame (render:keep_unmodified_copy 1)" ;;
    *) echo "; SDR copy: Hyprland's default" ;;
  esac
}
# hdr_recording_line LOADER-WORD BUILD-HAS RUNS PQ: the "HDR recordings" line for a
# start with HDR. Screen recorders that read the screen over KMS (gpu-screen-recorder:
# Omarchy's recorder) take a PQ screen for HDR only when its connector carries the
# compositor's HDR metadata, which OmacVM's driver offers with deep colour
# (linux-virtio-gpu-hdr-metadata.patch). LOADER-WORD: /run/omacvm/virtio-gpu;
# BUILD-HAS: this kernel's build has it (1/0); RUNS: that build is older than
# this boot, so it is the one running (1/0); PQ: Virtual-1 runs PQ now (1/0; SDR
# while the Mac cannot show PQ: display-sync's rule then has Hyprland clear it);
# FOLLOW: HDR only in full screen's state (display-sync/hdr-follow; "sdr": SDR
# because no window is in full screen, not because the Mac cannot show PQ).
hdr_recording_line() {
  local st=$1 has=${2:-0} runs=${3:-0} pq=${4:-1} follow=${5:-}
  if [[ $st != omacvm* || $st == "omacvm 8-bit"* ]]; then
    printf 'skip\t%s\n' "the 10-bit driver does not run (see HDR output)"
  elif (( has && runs && pq )); then
    printf 'ok\t%s\n' "the screen is HDR (PQ) now and tells recorders so: Omarchy's recorder (gpu-screen-recorder) makes SDR of it"
  elif (( has && runs )) && [[ $follow == sdr ]]; then
    printf 'ok\t%s\n' "the screen is SDR now (HDR only in full screen: no window in full screen) and tells recorders so: recordings as without HDR"
  elif (( has && runs )); then
    printf 'ok\t%s\n' "the screen is SDR now (the Mac cannot show PQ) and tells recorders so: recordings as without HDR"
  elif (( has )); then
    printf 'warn\t%s\n' "the driver with HDR metadata loads at the next start: shut the VM down and start it again (screen recordings come out grey until then)"
  else
    printf 'warn\t%s\n' "screen recordings come out grey: the running driver has no HDR metadata (Update VM, then shut the VM down and start it again; omacvm-virtio-gpu-build --status says why if it stays)"
  fi
}
# hdr_capture_line STATUS HDR: the "HDR captures" line, "status<TAB>detail", from
# `hypr-capture.sh --status` ("word<TAB>text"; empty from a VM without it) and
# whether this start has HDR (1/0). Screenshots and screen sharing of HDR apps
# (Chrome) at SDR white (#579); off HDR a missing fix changes nothing, so skip.
hdr_capture_line() {
  local w=${1%%$'\t'*} t=${1#*$'\t'} bad=skip
  (( ${2:-0} )) && bad=warn
  case $w in
    ok) printf 'ok\t%s\n' "$t" ;;
    own|pkg) printf 'skip\t%s\n' "$t" ;;
    other|missing|uncovered) printf '%s\t%s\n' "$bad" "$t" ;;
    *) printf '%s\t%s\n' "$bad" "OmacVM's fix for screenshots and screen sharing of HDR apps (Chrome) is not in this VM: Update VM" ;;
  esac
}
# zram_decider ROOT: the file whose [zram0] zram-size zram-generator takes (zram-generator.conf(5),
# 1.2.1): drop-ins by file name (bytes) across usr/lib, usr/local/lib, etc and run, the same
# name in a later of those folders hiding the earlier one, a link to /dev/null masking it; the
# last one that sets it wins; with none, the main file (the first of run, etc, usr/local/lib,
# usr/lib). Prints the path (without ROOT), or nothing (zram-generator's default).
zram_decider() {
  local r=${1%/} d f n p last=""
  local get='/^[[:space:]]*\[/ { s = $0; gsub(/[[:space:]]/, "", s); z = (s == "[zram0]"); next }
    z && /^[[:space:]]*zram-size[[:space:]]*=/ { f = 1 } END { exit !f }'
  while IFS= read -r n; do
    p=""
    for d in run etc usr/local/lib usr/lib; do
      f=$r/$d/systemd/zram-generator.conf.d/$n
      if [[ -e $f || -L $f ]]; then p=$f; break; fi
    done
    [[ -L $p && $(readlink "$p") == /dev/null ]] && continue
    awk "$get" "$p" 2>/dev/null && last=${p#"$r"}
  done < <(for d in usr/lib usr/local/lib etc run; do
             for f in "$r/$d/systemd/zram-generator.conf.d"/*.conf; do
               if [[ -e $f || -L $f ]]; then echo "${f##*/}"; fi
             done
           done | LC_ALL=C sort -u)
  if [[ -z $last ]]; then
    for d in run etc usr/local/lib usr/lib; do
      f=$r/$d/systemd/zram-generator.conf
      [[ -e $f ]] || continue
      awk "$get" "$f" 2>/dev/null && last=${f#"$r"}
      break
    done
  fi
  echo "$last"
}
# disk_sched_line ROOT DISK: the "disk scheduler" line, "status<TAB>detail". The VM's disk (DISK,
# e.g. nvme0n1) should have none: the Mac schedules the real I/O (#778). Omarchy 4.5's
# 60-omarchy-io-scheduler.rules sets kyber on every disk; OmacVM's 61-omacvm-io-scheduler.rules
# (src/disk/guest) sets none again on QEMU's disks. Another scheduler: OmacVM's rule is missing
# (Update VM), or a rule read after it sets one: its path, and the package it comes with (pacman
# -Qqo; then OmacVM's rule has to sort later) or "yours" (the user's own choice). udev reads
# /etc, /run and /usr/lib/udev/rules.d by file name; a name in /etc hides the same name in /run
# and /usr/lib, and /run hides /usr/lib.
disk_sched_line() {
  local root=${1%/} d=$2 s f n p seen=" " later=""
  [[ -n $d && -r $root/sys/block/$d/queue/scheduler ]] || { printf 'skip\t%s\n' "the VM's disk was not found"; return 0; }
  s=$(sed -n 's/.*\[\(.*\)\].*/\1/p' "$root/sys/block/$d/queue/scheduler")
  if [[ $s == none ]]; then printf 'ok\t%s\n' "none on $d: the Mac schedules the VM's disk I/O"; return 0; fi
  if [[ ! -s $root/etc/udev/rules.d/61-omacvm-io-scheduler.rules ]]; then
    printf 'warn\t%s\n' "$s on $d: OmacVM's rule is missing (Update VM / omacvm apply puts it back)"; return 0
  fi
  for f in "$root"/etc/udev/rules.d/*.rules "$root"/run/udev/rules.d/*.rules "$root"/usr/lib/udev/rules.d/*.rules; do
    n=${f##*/}
    [[ -f $f && $seen != *" $n "* ]] || continue
    seen+="$n "
    [[ $n > 61-omacvm-io-scheduler.rules ]] && grep -qs 'queue/scheduler' "$f" || continue
    p=$(pacman -Qqo "${f#"$root"}" 2>/dev/null | head -1)
    if [[ -n $p ]]; then later+=" ${f#"$root"} (package $p: OmacVM's rule has to come after it, Update VM once OmacVM has that)"
    else later+=" ${f#"$root"} (yours: your choice)"; fi
  done
  if [[ -n $later ]]; then printf 'warn\t%s\n' "$s on $d, set by a rule read after OmacVM's:$later"
  else printf 'warn\t%s\n' "$s on $d, not none: restart the VM, or run omacvm apply"; fi
}
# home_disk_line DISK SOURCE FSTYPE OPTIONS READS FREE SIZE: the "home disk" line, "status<TAB>detail",
# for a VM with one (OmacVM.app's data.img: the disk with the serial omacvm-home, docs/adr/0077).
# DISK is that disk (e.g. /dev/nvme1n1); SOURCE, FSTYPE and OPTIONS are what is mounted at /home
# (findmnt), READS is 1 when /home lists (xfs that stopped after an error still shows as mounted and
# answers every read with an error), FREE and SIZE are df's bytes (0 0: df said nothing). Under
# 5 GiB free it warns: the "free space" line is about / only. src/vm/base-install.sh makes
# the file system and its fstab line; discard gives what is deleted back to the Mac at once.
home_disk_line() {
  local d=${1#/dev/} src=$2 fs=$3 opt=$4 reads=$5 free=$6 size=$7
  if [[ $src != "/dev/$d" || $fs != xfs ]]; then
    printf 'fail\t%s\n' "the home disk ($d) is attached, but /home is on ${src:-nothing}${fs:+ ($fs)}: /etc/fstab has to mount it (LABEL=omacvm-home /home xfs noatime,discard,x-systemd.growfs 0 0)"
  elif [[ $reads != 1 ]]; then
    printf 'fail\t%s\n' "/home on $d does not read: xfs stopped after an error (journalctl -k -g XFS)"
  elif (( size > 0 && free < 5 * 1024 * 1024 * 1024 )); then
    printf 'warn\t%s\n' "only $(awk -v f="$free" -v s="$size" 'BEGIN { printf "%.1f of %.1f GiB", f / 1073741824, s / 1073741824 }') free on the home disk ($d): make it larger (VM window, Home disk › Change… with the VM shut down), or delete files in your home"
  elif [[ ,$opt, != *,discard,* ]]; then
    printf 'warn\t%s\n' "/home on xfs on $d, mounted without discard: what is deleted there keeps its space on the Mac until the weekly trim"
  else
    printf 'ok\t%s\n' "/home on xfs on $d (data.img), $(awk -v f="$free" -v s="$size" 'BEGIN { printf "%.1f of %.1f GiB free", f / 1073741824, s / 1073741824 }'); discard"
  fi
}
# zram_line SIZE_BYTES MEMTOTAL_KB DECIDER OURS: the "zram swap" line, "status<TAB>detail".
# OmacVM's cap is memory/guest/90-omacvm-zram.conf's min(ram / 4, 8192) MiB; up to 10 % over is
# fine (MemTotal moves a little with the kernel). Over it, the line says who decides (DECIDER,
# zram_decider's path) and what changes it (OURS = 1: OmacVM's 95-omacvm.conf is in place):
# Update VM only when that is what is missing; a file of the user's own in /etc is their choice.
zram_line() {
  local b=$1 kb=$2 who=$3 ours=$4 cap size capt w
  if [[ -z $b || $b == 0 ]]; then printf 'fail\t%s\n' "none (reboot after omacvm apply?)"; return 0; fi
  cap=$(( kb * 1024 / 4 )); (( cap > 8192 * 1048576 )) && cap=$(( 8192 * 1048576 ))
  size=$(awk -v b="$b" 'BEGIN { m = b / 1048576; s = m >= 1024 ? sprintf("%.1fG", m / 1024) : sprintf("%.1fM", m); sub(/\.0/, "", s); print s }')
  capt=$(awk -v b="$cap" 'BEGIN { m = b / 1048576; s = m >= 1024 ? sprintf("%.1fG", m / 1024) : sprintf("%.1fM", m); sub(/\.0/, "", s); print s }')
  case $who in
    /etc/systemd/zram-generator.conf.d/90-omacvm.conf|/etc/systemd/zram-generator.conf.d/95-omacvm.conf) ;;
    /etc/systemd/zram-generator.conf.d/*)
      printf 'ok\t%s\n' "$size, set by $who (yours; OmacVM's cap is $capt)"; return 0 ;;
  esac
  w=$who; [[ -n $w ]] || w="zram-generator's default"
  if (( b * 10 <= cap * 11 )); then
    printf 'ok\t%s\n' "$size (OmacVM's cap: a quarter of the memory, at most 8 GiB)"
  elif [[ $ours != 1 ]]; then
    printf 'warn\t%s\n' "$size, over OmacVM's cap of $capt (set by $w): Update VM (omacvm apply), then restart the VM"
  elif [[ $who == /etc/systemd/zram-generator.conf.d/95-omacvm.conf ]]; then
    printf 'warn\t%s\n' "$size, over OmacVM's cap of $capt: the cap applies at the VM's next restart"
  else
    printf 'warn\t%s\n' "$size, over OmacVM's cap of $capt: $w is read after OmacVM's file and sets it"
  fi
}
# ghostty_line INSTALLED JSON LIBRARY [MARKER ZINKOFF RECORD]: the "Ghostty" line,
# "status<TAB>detail" (nothing when Ghostty is not installed). Ghostty 1.2 and newer need OpenGL
# 4.3, the VM's GPU gives 4.1, so OmacVM's EGL vendor library starts Ghostty alone on Mesa's CPU
# renderer, or on Zink over Venus with 4.3 when the app asks (ADR 0064). MARKER 1: host.env has
# OMACVM_GLZINK=1 (OmacVM.app's experimental setting, Vulkan on KosmicKrisp); ZINKOFF 1: a Venus
# context of Ghostty was lost in this boot (/run/omacvm/gl-zink-off); RECORD: a running Ghostty's line from
# the library, "PID ASKED GOT WHY" (ghostty_running), "" for none. No GL call: glvnd's file and
# the library, which has those parts when it names the variables it sets.
ghostty_line() {
  local cpu="draws on the VM's CPU (Mesa's llvmpipe): it needs OpenGL 4.3, the VM's GPU gives 4.1; fast output keeps about 2 of the VM's cores busy (more in a bigger window), Alacritty and Kitty draw on the Mac's GPU; with Ghostty as the default terminal, Omarchy's screensaver draws on the CPU too (off: omarchy-toggle-screensaver or omacvm enable no-idle-lock)"
  local gpu="draws on the Mac's GPU (Zink over Venus with OpenGL 4.3, OmacVM.app's experimental setting); if the Mac refuses its GPU commands (also when the VM's graphics memory is used up) that Ghostty ends or stops responding: close it (programs in it end)"
  local lost="draws on the VM's CPU (Mesa's llvmpipe): Ghostty on the Mac's GPU lost its GPU context in this boot, so Ghostty stays off the Mac's GPU until the VM starts again"
  local rec=${6:-} asked got why
  [[ $1 == 1 ]] || return 0
  if ! [[ -f $2 && -f $3 ]] || ! grep -qaF LIBGL_ALWAYS_SOFTWARE "$3"; then
    printf 'fail\t%s\n' "opens no window: it needs OpenGL 4.3, the VM's GPU gives 4.1, and OmacVM's EGL vendor library that starts it on the CPU is missing or older: omacvm apply, then log out and in (until then: LIBGL_ALWAYS_SOFTWARE=1 ghostty)"
    return 0
  fi
  if [[ -n $rec ]]; then   # a running Ghostty: what the library asked for and what Mesa took
    read -r _ asked got why <<< "$rec"
    case $asked/$got/$why in
      zink/zink/*) printf 'ok\t%s\n' "$gpu" ;;
      zink/*) printf 'warn\t%s\n' "draws on the VM's CPU: OmacVM.app asks for the Mac's GPU, but Zink did not start and Mesa took $got instead" ;;
      llvmpipe/*/zinkoff) printf 'warn\t%s\n' "$lost" ;;
      llvmpipe/*/glversion) printf 'ok\t%s\n' "$cpu (MESA_GL_VERSION_OVERRIDE is set in its environment, so not on the Mac's GPU)" ;;
      llvmpipe/*) printf 'ok\t%s\n' "$cpu" ;;
      *) printf 'ok\t%s\n' "uses the driver its environment chose ($why is set): $got" ;;
    esac
    return 0
  fi
  if [[ ${4:-0} == 1 ]] && ! grep -qaF OMACVM_GLZINK "$3"; then
    printf 'warn\t%s\n' "draws on the VM's CPU: OmacVM.app asks for the Mac's GPU, but this VM's EGL library is older: Update VM, then quit Ghostty (or log out and in)"
  elif [[ ${4:-0} == 1 && ${5:-0} == 1 ]]; then
    printf 'warn\t%s\n' "$lost"
  elif [[ ${4:-0} == 1 ]]; then
    printf 'ok\t%s\n' "the next Ghostty $gpu"
  else
    printf 'ok\t%s\n' "$cpu"
  fi
}
# ghostty_running LINE PROC: LINE ("PID ASKED GOT WHY", the EGL library's record) when PID is a
# running Ghostty (PROC/PID/comm), else nothing; a line of any other form is ignored.
ghostty_running() {
  local re='^([0-9]+) (zink|llvmpipe|own) ([A-Za-z0-9_?]+) ([A-Za-z_]+)$' c
  [[ $1 =~ $re ]] || return 0
  c=$(head -c 32 "$2/${BASH_REMATCH[1]}/comm" 2>/dev/null)
  [[ $c == ghostty ]] && printf '%s\n' "$1"
  return 0
}
# mpv's defaults (app/guest/venus/mpv.sh): vo=gpu (gpu-next leaks a file per
# frame on virgl and stops drawing after ~17 s), and OpenGL while the VM has Venus (on Vulkan mpv
# shows no video yet).
mpv_row() {   # mpv_row [vulkan]
  if ! command -v mpv >/dev/null; then skip "mpv" "not installed"
  elif ! grep -qx 'vo=gpu' /etc/mpv/mpv.conf 2>/dev/null; then bad "mpv" "gpu-next would stop drawing after ~17 s of video: omacvm apply"
  elif [[ ${1:-} == vulkan ]] && ! grep -qx 'gpu-api=opengl' /etc/mpv/mpv.conf; then bad "mpv" "would draw with Vulkan and show no video: omacvm apply"
  else ok "mpv" "vo=gpu${1:+ with OpenGL} (gpu-next stops drawing after ~17 s here${1:+; on Vulkan no video yet})"; fi
}
case $TYPE in
app)
  section "OmacVM.app"
  check "display follows the window" "omacvm-display-sync" pgrep -u "$U" -f omacvm-display-sync
  check "QEMU guest agent" "clean shutdown fallback" systemctl is-active -q qemu-guest-agent
  # Fast network (vmnet through omacvm-netd on the Mac), else QEMU's user network.
  if [[ $GW == 192.168.77.1 ]]; then
    a=$(ip -4 -o addr show scope global 2>/dev/null | awk '{ print $4; exit }')
    # On here or turned on with the app's button (no apply since then).
    ok "fast network" "vmnet, ${a%/*}"
  elif [[ $FAST_NET == on ]]; then
    # The app's button may have turned it off since; the Mac's check knows.
    skip "fast network" "not this start: QEMU's user network (omacvm check on the Mac says why)"
  else skip "fast network" "off (experimental: omacvm enable fast-network)"; fi
  check "power key" "Quit on the Mac shuts down" test -f /etc/systemd/logind.conf.d/90-omacvm-app-power.conf
  if [[ -f /etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf ]]; then ok "suspend" "off, the Mac's sleep pauses the VM"
  else bad "suspend" "not disabled: omacvm apply"; fi
  # Idle power: virtio-gpu's vblank timer stops 100 ms after a frame (DRM's default: 5 s).
  vb=$(cat /sys/module/drm/parameters/vblankoffdelay 2>/dev/null)
  if [[ $vb == 100 ]]; then ok "display vblank" "stops 100 ms after a frame"
  elif [[ -z $vb ]]; then skip "display vblank" "no DRM vblank setting in this kernel"
  else warn "display vblank" "runs ${vb} ms after each frame (omacvm apply sets 100 ms)"; fi
  FEATURE=vulkan
  if [[ ${OMACVM_FEATURE_vulkan:-off} == on && ! -f /etc/vulkan/icd.d/omacvm_venus_icd.json ]]; then
    bad "Vulkan (OmacVM's Mesa)" "on, but OmacVM's Mesa is not installed: omacvm apply (its log says why)"
  elif [[ -f /etc/vulkan/icd.d/omacvm_venus_icd.json ]]; then
    if ! /usr/local/share/omacvm/app/guest/venus/install.sh --venus-on; then
      skip "Vulkan (OmacVM's Mesa)" "on from the VM's next start (shut it down in OmacVM.app, then start it again)" 1
    else
      if command -v vulkaninfo >/dev/null; then
        check "Vulkan (OmacVM's Mesa)" "venus" bash -c 'VK_LOADER_DRIVERS_DISABLE=virtio_icd.json vulkaninfo --summary 2>/dev/null | grep -q "driverName *= venus"'
      else skip "Vulkan (OmacVM's Mesa)" "not checked: vulkaninfo missing (vulkan-tools)"; fi
      check "OpenCL (rusticl on Zink)" "a zink device" bash -c 'RUSTICL_ENABLE=zink clinfo -l 2>/dev/null | grep -q zink'
      check "WebGPU in Chromium" "\"Chromium (WebGPU)\" in the menu (omacvm-chromium-webgpu)" test -x /usr/local/bin/omacvm-chromium-webgpu
    fi
  elif [[ ${OMACVM_FEATURE_gpu_compute:-on} == off ]]; then
    FEATURE=gpu-compute
    skip "WebGPU and GPU compute" "off (omacvm enable gpu-compute)"
  elif [[ -f /etc/environment.d/90-omacvm-opencl.conf || -f /var/lib/omacvm/opencl-off ]]; then
    # Graphics Vulkan, gpu-compute on: the distro's rusticl on Zink on Venus (venus/opencl.sh).
    FEATURE=gpu-compute
    if [[ -f /var/lib/omacvm/opencl-off ]]; then
      skip "OpenCL (rusticl on Zink)" "off on this Mac: $(head -1 /var/lib/omacvm/opencl-off) (on MoltenVK, macOS 15: omacvm enable vulkan)"
    elif ! /usr/local/share/omacvm/app/guest/venus/install.sh --venus-on; then
      skip "OpenCL (rusticl on Zink)" "with Vulkan from the VM's next start"
    elif RUSTICL_ENABLE=zink ZINK_DEBUG=quiet clinfo -l 2>/dev/null | grep -q zink; then
      ok "OpenCL (rusticl on Zink)" "$(RUSTICL_ENABLE=zink ZINK_DEBUG=quiet clinfo -l 2>/dev/null | sed -n 's/.*Device #0: //p' | head -1)"
    else
      bad "OpenCL (rusticl on Zink)" "no device: on MoltenVK (macOS 15) Zink needs OmacVM's Mesa (omacvm enable vulkan)"
    fi
    # WebGPU in Chromium: the launcher, on a Venus driver with shared semaphores (OmacVM's vulkan-virtio build).
    if [[ ! -x /usr/local/bin/omacvm-chromium-webgpu ]]; then
      bad "WebGPU in Chromium" "no \"Chromium (WebGPU)\" launcher: omacvm apply"
    elif [[ $(pacman -Q omacvm-vulkan-virtio vulkan-virtio 2>/dev/null) == *omacvm* ]]; then
      ok "WebGPU in Chromium" "\"Chromium (WebGPU)\" in the menu (omacvm-chromium-webgpu)"
    else
      skip "WebGPU in Chromium" "after OmacVM's Venus driver build ($(pacman -Q omacvm-vulkan-virtio 2>/dev/null || pacman -Q vulkan-virtio 2>/dev/null || echo "no vulkan-virtio") now; the VM builds it after its next start)"
    fi
  elif [[ ${OMACVM_GRAPHICS:-} == vulkan ]]; then
    # Graphics Vulkan and gpu-compute on, but venus/opencl.sh did not get
    # through (its packages: an old package list on a VM not updated for a while).
    FEATURE=gpu-compute
    why=$(missing_pkgs opencl-mesa clinfo)
    bad "WebGPU and GPU compute" "on, but not set up: ${why:-r on this row (omacvm apply on the Mac; its log says why)}"
  else skip "Vulkan, WebGPU, GPU compute" "off: Graphics gives this VM OpenGL only (omacvm graphics; macOS 15: omacvm enable vulkan)"; fi
  # mpv: vo=gpu, with OpenGL while the VM has Venus (Graphics Vulkan or the vulkan feature: venus/mpv.sh).
  FEATURE=""
  if [[ ${OMACVM_GRAPHICS:-} == vulkan || ${OMACVM_FEATURE_vulkan:-off} == on ]]; then mpv_row vulkan; else mpv_row; fi
  if user_active omacvm-clipboard.service; then ok "clipboard" "both ways (omacvm-clipboard)"
  else bad "clipboard" "omacvm-clipboard.service not running (the app passes the port: started from OmacVM.app?)"; fi
  if [[ ! -e /dev/virtio-ports/org.omacvm.display ]]; then
    skip "every Mac display" "no display port: an OmacVM.app from before external displays (omacvm update)"
  elif user_active omacvm-displays.service; then
    n=$(as_user hyprctl monitors -j 2>/dev/null | jq '[.[] | select(.name | test("^Virtual-"))] | length' 2>/dev/null || echo "?")
    # Pause drawing while hidden (the app's switch): whether the agent can, and what it turned off now.
    pz=$(as_user omacvm-displays pause 2>/dev/null)
    # While one is paused the agent holds Hyprland's wake on moves/keys off (wake_off; older agents: none).
    pz=$(jq -r 'if .able then "pause while hidden: ready" + (if (.paused | length) > 0 then " (drawing paused on " + (.paused | join(", ")) + ": its Mac window is out of sight" + (if ((.wake_off // []) | length) > 0 then "; Hyprland'"'"'s wake on moves and keys held off meanwhile" else "" end) + ")" else "" end) else empty end' <<<"$pz" 2>/dev/null)
    ok "every Mac display" "external displays $(as_user omacvm-displays state 2>/dev/null || echo "?"), $n output(s) now${pz:+, $pz}"
    # What each display really shows (a small screenshot): only Hyprland's grey
    # where the desktop should be means no wallpaper and no bar were drawn.
    desk=$(as_user omacvm-displays desktop 2>/dev/null)
    dark=$(jq -r '.undrawn // [] | join(", ")' <<<"$desk" 2>/dev/null)
    off=$(jq -r '.misplaced // [] | join("; ")' <<<"$desk" 2>/dev/null)
    fixes=$(jq -r '.repairs.count // 0' <<<"$desk" 2>/dev/null)
    if [[ -n $dark ]]; then bad "desktop" "nothing drawn on $dark, only Hyprland's grey${off:+ ($off)}: omarchy-restart-shell; journalctl --user -u omacvm-displays"
    elif [[ -n $off ]]; then bad "desktop" "wallpaper not on its display: $off (omarchy-restart-shell)"
    elif [[ -z $desk ]]; then skip "desktop" "omacvm-displays desktop gave nothing"
    else ok "desktop" "wallpaper drawn on every display without windows$([[ ${fixes:-0} != 0 ]] && echo " (shell restarted $fixes time(s) to draw it)")"; fi
  else bad "every Mac display" "omacvm-displays.service not running: omacvm apply"; fi
  mport=0; [[ -e /dev/virtio-ports/org.omacvm.media ]] && mport=1
  mrun=0; user_active omacvm-media.service && mrun=1
  r=$(media_line "$mport" "$mrun" "$( (( mport )) && as_user omacvm-media status 2>/dev/null)")
  case ${r%%$'\t'*} in
    ok) ok "media controls" "${r#*$'\t'}" ;;
    warn) warn "media controls" "${r#*$'\t'}" ;;
    fail) bad "media controls" "${r#*$'\t'}" ;;
    *) skip "media controls" "${r#*$'\t'}" ;;
  esac
  if as_user pactl list short sinks 2>/dev/null | grep -q .; then ok "sound" "$(as_user pactl list short sinks 2>/dev/null | head -1 | cut -f2)"
  else bad "sound" "no PipeWire sink: omacvm apply"; fi
  if as_user hyprctl monitors -j 2>/dev/null | jq -e '.[0].refreshRate' >/dev/null 2>&1; then
    ok "display" "$(as_user hyprctl monitors -j | jq -r '.[0] | "\(.width)x\(.height) @\(.refreshRate | floor) Hz, scale \(.scale)"')"
  fi
  # The display sync stops following an output that keeps changing (a loop)
  # and writes why; nothing written: it never had to.
  held=$RUN/omacvm/display-sync/held
  if [[ -s $held ]]; then
    bad "display sync" "held $(wc -l < "$held") time(s) this session, last: $(tail -1 "$held" | cut -d' ' -f2-)"
  fi
  r=$(as_user glxinfo -B 2>/dev/null | sed -n 's/^OpenGL renderer string: //p')
  [[ -z $r ]] && r=$(as_user eglinfo -B 2>/dev/null | sed -n 's/^OpenGL core profile renderer: //p;s/^OpenGL renderer: //p' | head -1)
  case $r in
    *virgl*) ok "GPU" "$r" ;;
    "") skip "GPU" "no glxinfo/eglinfo to ask (mesa-utils)" ;;
    *) bad "GPU" "software rendering: $r" ;;
  esac
  # Vulkan (Venus), with the app's Vulkan switch on: the driver must size GPU
  # memory to the Mac's pages, or every Vulkan app fails to start.
  FEATURE=graphics
  # (OmacVM's Mesa above has its own Venus driver; the distro's is not used then.)
  vk=$(/usr/local/share/omacvm/app/guest/venus/vulkan-virtio.sh --status 2>/dev/null)
  [[ -f /etc/vulkan/icd.d/omacvm_venus_icd.json ]] && vk=omacvm
  # Without vulkaninfo (vulkan-tools) nothing was asked: not checked, not "no device" (#332).
  case ${vk%% *} in
    ok|update) command -v vulkaninfo >/dev/null || vk="novkinfo ${vk#* }" ;;
  esac
  case ${vk%% *} in
    omacvm) ;;
    novkinfo) skip "Vulkan (Venus)" "not checked: vulkaninfo missing (vulkan-tools; omacvm apply installs it); ${vk#* }" ;;
    ok) if v=$(vulkaninfo --summary 2>/dev/null | sed -n 's/^[[:space:]]*deviceName[[:space:]]*= //p' | grep -m1 Venus); then ok "Vulkan (Venus)" "$v, ${vk#* }"
        else bad "Vulkan (Venus)" "${vk#* }, but vulkaninfo finds no Venus device"; fi ;;
    update) if v=$(vulkaninfo --summary 2>/dev/null | sed -n 's/^[[:space:]]*deviceName[[:space:]]*= //p' | grep -m1 Venus); then ok "Vulkan (Venus)" "$v, ${vk#* } (built after the VM's next start, or omacvm apply)"
            else bad "Vulkan (Venus)" "${vk#* }, but vulkaninfo finds no Venus device"; fi ;;
    needed) bad "Vulkan (Venus)" "${vk#* }: omacvm apply" ;;
    no-venus|no-pages) skip "Vulkan (Venus)" "${vk#* }" ;;
    *) skip "Vulkan (Venus)" "not known (an OmacVM from before this check: omacvm apply)" ;;
  esac
  # FIFO Vulkan windows at the display's rate: the session leaves out Mesa's Wayland
  # commit timing (omacvm-vulkan-present sets MESA_VK_WSI_DEBUG=nowlts); a Mesa that
  # no longer knows the word ignores it and FIFO windows run at 45-50 fps on 60 Hz.
  if [[ " ok update omacvm " == *" ${vk%% *} "* ]] && grep -qx 'OMACVM_VKWINDOWS=1' /run/omacvm/host.env 2>/dev/null; then
    lib=$(ls /opt/omacvm-mesa/lib/libvulkan_virtio.so /usr/lib/libvulkan_virtio.so 2>/dev/null | head -1)
    if [[ -z $lib ]]; then skip "Vulkan windows' pacing" "no Venus driver library found"
    elif grep -aq nowlts "$lib"; then ok "Vulkan windows' pacing" "at the display's rate (no Wayland commit timing)"
    else warn "Vulkan windows' pacing" "this Mesa ignores MESA_VK_WSI_DEBUG=nowlts: FIFO windows may run below the display's rate"; fi
  fi
  FEATURE=""
  # HDR and 10-bit colour (the app's switch, ADR 0049): this start asked for it
  # (omacvm.deepcolor=1); the 10-bit driver's loader says which driver runs.
  # While PQ, display-sync's window rule keeps Hyprland from tone-mapping
  # windows (Chrome looked gray): its file "tonemap" says clamp, sent to this
  # Hyprland (its file "instance"; a quick re-login starts a new one).
  # HDR only in full screen (the app's experimental switch, ADR 0074):
  # omacvm-displays' state in display-sync/hdr-follow: "sdr" (no window in
  # full screen: the HDR-off path), "pq", "off" or "declined: why".
  if grep -qx 'OMACVM_DEEPCOLOR=1' /run/omacvm/host.env 2>/dev/null; then
    st=$(cat /run/omacvm/virtio-gpu 2>/dev/null)
    out=$(as_user hyprctl monitors -j 2>/dev/null | jq -r '.[] | select(.name == "Virtual-1") | "\(.currentFormat) \(.colorManagementPreset)"' 2>/dev/null)
    follow=$(cat "$RUN/omacvm/display-sync/hdr-follow" 2>/dev/null)
    fnote=""
    case $follow in
      pq) fnote="; HDR only in full screen: a window is in full screen" ;;
      declined:*) fnote="; HDR only in full screen is on but HDR stays on all the time (${follow#declined: })" ;;
    esac
    case "$st|$out" in
      omacvm*"|XRGB2101010 hdr"|omacvm*"|XBGR2101010 hdr")
        keep=$(hdr_copy_note "$(as_user hyprctl getoption render:keep_unmodified_copy 2>/dev/null)")
        dsync=$RUN/omacvm/display-sync
        if [[ $(cat "$dsync/tonemap" 2>/dev/null) != clamp || $(cat "$dsync/instance" 2>/dev/null) != "$(ls -t "$RUN/hypr" 2>/dev/null | head -1)" ]]; then
          warn "HDR output" "Virtual-1 is HDR (PQ), but Hyprland tone-maps the windows (pages look gray): no tonemap = \"clamp\" window rule from omacvm-display-sync"
        elif [[ $follow == declined:* ]]; then warn "HDR output" "10-bit, HDR (PQ) on the main window's display$keep$fnote"
        else ok "HDR output" "10-bit, HDR (PQ) on the main window's display$keep$fnote"; fi ;;
      omacvm*"|XRGB8888 srgb"|omacvm*"|XBGR8888 srgb")
        if [[ $follow == sdr ]]; then ok "HDR output" "8-bit SDR now (HDR only in full screen, experimental): HDR (PQ) while a window on the main window's display is in full screen"
        else warn "HDR output" "the 10-bit driver runs, but Virtual-1 is ${out:-not known} (an own rule for it in monitors.lua?)"; fi ;;
      omacvm*"|XRGB2101010 "*|omacvm*"|XBGR2101010 "*) ok "HDR output" "10-bit colour (${out#* }); HDR where the app's window shows it" ;;
      omacvm*) warn "HDR output" "the 10-bit driver runs, but Virtual-1 is ${out:-not known} (an own rule for it in monitors.lua?)" ;;
      *) warn "HDR output" "the app asked for 10-bit colour, but the stock driver runs: ${st#stock }$( [[ -z $st ]] && echo "no word from omacvm-virtio-gpu-load (omacvm apply, then restart the VM)")" ;;
    esac
  fi
  # Screenshots, colour picks and screen sharing of HDR apps at SDR white: OmacVM's
  # cm_helpers.glsl for the Hyprland it was made for (app/guest/hypr-capture/).
  hdr=0; grep -qx 'OMACVM_DEEPCOLOR=1' /run/omacvm/host.env 2>/dev/null && hdr=1
  IFS=$'\t' read -r hs ht < <(hdr_capture_line "$(/usr/local/lib/omacvm/hypr-capture/hypr-capture.sh --status "$U" 2>/dev/null)" "$hdr")
  case $hs in
    ok) ok "HDR captures" "$ht" ;;
    warn) warn "HDR captures" "$ht" ;;
    *) skip "HDR captures" "$ht" ;;
  esac
  # Screen recordings of the HDR screen (gpu-screen-recorder over KMS): the
  # connector's HDR metadata, from OmacVM's driver of this boot.
  if (( hdr )); then
    vk=/usr/local/lib/omacvm/virtio-gpu/$(uname -r)/virtio-gpu.ko; has=0; runs=0
    [[ -f $vk ]] && ! grep -q '^hdr_metadata:' "${vk%/*}/without" 2>/dev/null &&
      grep -a -q drm_connector_attach_hdr_output_metadata_property "$vk" && has=1
    [[ -f $vk ]] && (( $(stat -c %Y "$vk") < $(date +%s) - $(cut -d. -f1 /proc/uptime) )) && runs=1
    pq=0; [[ ${out#* } == hdr ]] && pq=1   # Virtual-1's preset, from the HDR output line
    IFS=$'\t' read -r rs rt < <(hdr_recording_line "$(cat /run/omacvm/virtio-gpu 2>/dev/null)" "$has" "$runs" "$pq" "$follow")
    case $rs in
      ok) ok "HDR recordings" "$rt" ;;
      warn) warn "HDR recordings" "$rt" ;;
      *) skip "HDR recordings" "$rt" ;;
    esac
  fi
  # OmacVM's virtio-gpu driver fits this kernel.
  IFS=$'\t' read -r gs gd < <(driver_line "$(omacvm-virtio-gpu-build --status 2>/dev/null)")
  case $gs in
    ok) ok "Graphics driver" "$gd" ;;
    warn) warn "Graphics driver" "$gd" ;;
    *) skip "Graphics driver" "$gd" ;;
  esac
  # The compositor's damage reaches QEMU (OmacVM's driver when the start asks
  # for it with "Copy only what changed" or "Draw only what changed", or the
  # kernel's own fix, which 7.4 and newer have also without a build of ours).
  asked=0; grep -qx 'OMACVM_DAMAGE=1' /run/omacvm/host.env 2>/dev/null && asked=1
  fix=$(cat "/usr/local/lib/omacvm/virtio-gpu/$(uname -r)/damage" 2>/dev/null)
  if [[ -z $fix ]] && (( $(vercmp "$(uname -r)" 7.4) >= 0 )); then fix=kernel; fi
  IFS=$'\t' read -r ds dd < <(damage_line "$fix" "$(cat /run/omacvm/virtio-gpu 2>/dev/null)" "$asked")
  case $ds in
    ok) ok "Changed parts" "$dd" ;;
    warn) warn "Changed parts" "$dd" ;;
    *) skip "Changed parts" "$dd" ;;
  esac
  # Pointer on its own layer (the app's experimental switch): this start asked
  # for it (omacvm.pointerplane=2; =1 from an app that shows it on its main
  # display only, 3.2.4 and older); the driver's loader says whether the
  # cursor plane shows, and Hyprland must put the pointer there.
  if grep -qxE 'OMACVM_POINTERPLANE=[12]' /run/omacvm/host.env 2>/dev/null; then
    st=$(cat /run/omacvm/virtio-gpu 2>/dev/null)
    hw=$(as_user hyprctl getoption cursor:no_hardware_cursors -j 2>/dev/null | jq -r '.int' 2>/dev/null)
    if grep -qx 'OMACVM_POINTERPLANE=1' /run/omacvm/host.env; then
      warn "Pointer layer" "this app shows the pointer layer on its main display only: Hyprland draws the pointer (update OmacVM.app)"
    elif grep -qx 'OMACVM_HWCURSOR=1' /run/omacvm/host.env; then
      skip "Pointer layer" "macPointer is on: the Mac's own cursor shows the pointer"
    elif [[ $st != *cursor_plane=1* ]]; then
      warn "Pointer layer" "the switch is on, but the stock driver runs: ${st#stock }$( [[ -z $st ]] && echo "no word from omacvm-virtio-gpu-load (omacvm apply, then restart the VM)")"
    elif [[ $hw != 0 ]]; then
      warn "Pointer layer" "the cursor plane is there, but Hyprland draws the pointer (cursor:no_hardware_cursors ${hw:-unknown}: an own setting in the Hyprland config?)"
    else
      ok "Pointer layer" "on the cursor plane (experimental): pointer moves do not redraw the screen"
    fi
  fi
  # Mac pointer for the VM (the app's hidden macPointer): this start asked for
  # it (omacvm.hwcursor=1). It runs when Omarchy's aquamarine sends cursor
  # hotspots, or OmacVM's is built for the installed package (omacvm-app-host
  # then wrote mac-pointer.env, with LD_LIBRARY_PATH for OmacVM's and the
  # running Hyprland loaded it), and Hyprland puts the pointer on the cursor
  # plane; else Hyprland draws the pointer as without the setting.
  if grep -qx 'OMACVM_HWCURSOR=1' /run/omacvm/host.env 2>/dev/null; then
    aqok=1
    aq=$(/usr/local/lib/omacvm/aquamarine/omacvm-aquamarine-build --status 2>/dev/null) || aqok=0
    hw=$(as_user hyprctl getoption cursor:no_hardware_cursors -j 2>/dev/null | jq -r '.int' 2>/dev/null)
    hp=$(pgrep -x Hyprland | head -n1)
    if [[ ! -f /run/omacvm/mac-pointer.env && $aqok == 1 ]]; then
      warn "Mac pointer" "macPointer is on, but Hyprland draws the pointer: aquamarine with cursor hotspots came after this start (restart the VM)"
    elif [[ ! -f /run/omacvm/mac-pointer.env ]]; then
      warn "Mac pointer" "macPointer is on, but Hyprland draws the pointer: aquamarine with cursor hotspots is ${aq:-not installed (omacvm apply)} (sudo omacvm-aquamarine-build, then restart the VM)"
    elif grep -q '^LD_LIBRARY_PATH=' /run/omacvm/mac-pointer.env &&
         { [[ -z $hp ]] || ! grep -q ' /usr/local/lib/omacvm/aquamarine/' "/proc/$hp/maps" 2>/dev/null; }; then
      warn "Mac pointer" "macPointer is on, but the running Hyprland has Omarchy's aquamarine (restart the VM)"
    elif [[ $hw != 0 ]]; then
      warn "Mac pointer" "the cursor plane is there, but Hyprland draws the pointer (cursor:no_hardware_cursors ${hw:-unknown}: an own setting in the Hyprland config?)"
    else
      ok "Mac pointer" "the Mac's own cursor shows the pointer (experimental; $aq)"
    fi
  fi
  # Video decoding on the Mac's media engine (an app with it lists decoders).
  drv=virtio_gpu; [[ -f /usr/local/lib/dri/omacvm_drv_video.so ]] && drv=omacvm
  # The shim prints the Mac's per-VM limit (past it, players decode on the CPU).
  va=$(as_user env LIBVA_DRIVER_NAME=$drv LIBVA_DRIVERS_PATH=/usr/local/lib/dri:/usr/lib/dri \
      OMACVM_VA_DEBUG=1 vainfo --display drm 2>&1)
  v=$(sed -n 's/^[[:space:]]*VAProfile\([A-Za-z0-9]*\)[[:space:]]*:[[:space:]]*VAEntrypointVLD$/\1/p' <<<"$va" | tr '\n' ' ')
  lim=$(sed -n 's/^omacvm_drv_video: the Mac keeps at most \([1-9][0-9]*\) decoders.*/\1/p' <<<"$va" | head -1)
  # VA-API that does not start (vaInitialize failed): the line that says why.
  vafail=$(/usr/local/share/omacvm/vdec/guest/vdecd.sh vafail <<<"$va" 2>/dev/null)
  if [[ -n $v ]]; then ok "video decoding" "the Mac's media engine: $v${lim:+(at most $lim at once, more decode on the CPU)}"
  elif ! command -v vainfo >/dev/null; then skip "video decoding" "no vainfo (omacvm apply installs it)"
  elif [[ -n $vafail ]]; then bad "video decoding" "VA-API does not start, videos decode on the CPU: $vafail"
  else skip "video decoding" "no decoders (OmacVM.app older than the video decoding?)"; fi
  # Arch Linux ARM's Chromium decodes through V4L2 (omacvm-vdec + omacvm-vdecd).
  FEATURE=chromium-video
  if command -v chromium >/dev/null; then
    s=$(cat /run/omacvm-vdec/status 2>/dev/null || true)
    # A module built after it was loaded (an update while a video played): the old one serves until then.
    pend=""; m=$(modinfo -F srcversion omacvm_vdec 2>/dev/null || true)
    [[ -n $m && -e /sys/module/omacvm_vdec && $(cat /sys/module/omacvm_vdec/srcversion 2>/dev/null) != "$m" ]] &&
      pend=" (an update waits: restart the VM)"
    if [[ $CHROMIUM_VIDEO != on ]]; then skip "video decoding in Chromium" "off (omacvm enable chromium-video)"
    elif [[ -z $v && -n $vafail ]]; then skip "video decoding in Chromium" "VA-API does not start (see video decoding)"
    elif [[ -z $v ]]; then skip "video decoding in Chromium" "no decoders on the Mac's side"
    elif [[ ! -f /etc/systemd/system/omacvm-vdecd.service ]]; then
      vpkg=$(missing_pkgs dkms make gcc)
      bad "video decoding in Chromium" "not set up: ${vpkg:-r on this row (omacvm apply on the Mac)}"
    elif [[ ! -e /dev/omacvm-vdec ]]; then bad "video decoding in Chromium" "no module for kernel $(uname -r) yet: omacvm apply, or reboot after an update"
    elif ! systemctl is-active -q omacvm-vdecd || [[ -z $s ]]; then
      w=$(/usr/local/share/omacvm/vdec/guest/vdecd.sh why 2>/dev/null)
      bad "video decoding in Chromium" "omacvm-vdecd down: ${w:-not running (journalctl -u omacvm-vdecd)}$pend"
    elif ! as_user /usr/local/lib/omacvm/chromium-flags.py check; then bad "video decoding in Chromium" "Chromium's flags or its no-AV1 extension missing: omacvm apply"
    else ok "video decoding in Chromium" "V4L2 -> the Mac's media engine: $s$pend"; fi
  fi
  # Prefer VP9 on YouTube (youtube-vp9, experimental): the no-AV1 extension as
  # an external extension of Chrome and Chromium (youtube-vp9/guest/install.sh).
  FEATURE=youtube-vp9
  y=$(/usr/local/share/omacvm/youtube-vp9/guest/install.sh --status 2>/dev/null || echo "bad its status did not run")
  if [[ ${OMACVM_FEATURE_youtube_vp9:-off} == on ]]; then
    if [[ ${y%% *} == ok ]]; then
      ok "Prefer VP9 on YouTube" "Chrome and Chromium get the no-AV1 extension (${y#ok }) at their next start: YouTube sends VP9"
    elif [[ $y == none ]]; then bad "Prefer VP9 on YouTube" "on, but not set up: omacvm apply"
    else bad "Prefer VP9 on YouTube" "${y#bad }: omacvm apply"; fi
  elif [[ $y != none ]]; then bad "Prefer VP9 on YouTube" "off, but its extension is still named for Chrome or Chromium: omacvm apply"
  else skip "Prefer VP9 on YouTube" "off (experimental: omacvm enable youtube-vp9)"; fi
  FEATURE=""
  if [[ $drv == omacvm ]] && command -v firefox >/dev/null; then
    check "video decoding in Firefox" "the driver shim is on ld.so's path (Firefox's sandbox)" \
      grep -qx /usr/local/lib/dri /etc/ld.so.conf.d/omacvm-video.conf
  fi
  # Videos at their own size where the decoder's surface is larger (H.264 1080p: 1088 rows):
  # the EGL vendor library hands apps' video imports to the shim (ADR 0063).
  if [[ $drv == omacvm ]]; then
    egl=/etc/glvnd/egl_vendor.d/10_omacvm.json
    if [[ -f $egl && -f /usr/local/lib/libEGL_omacvm.so.0 ]]; then
      if grep -qx 'OMACVM_VALOGICAL=1' /run/omacvm/host.env 2>/dev/null; then
        ok "video at its own size" "EGL vendor library in front of Mesa's: Chrome and mpv show H.264 1080p without 8 extra rows"
      else
        skip "video at its own size" "EGL vendor library installed; OmacVM.app 3.2.11 or newer uses it"
      fi
    elif [[ -f $egl ]]; then
      bad "video at its own size" "glvnd's 10_omacvm.json names a library that is missing: omacvm apply"
    else
      warn "video at its own size" "no EGL vendor library (it did not build: EGL headers?): H.264 1080p shows 8 extra rows in Chrome and mpv"
    fi
  fi
  # Ghostty needs OpenGL 4.3: on Mesa's CPU renderer, Ghostty alone, or on Zink when the app asks
  # (ADR 0064); a running Ghostty's driver from the library's record, read as the user.
  gi=0; command -v ghostty >/dev/null && gi=1
  gm=0; grep -qx 'OMACVM_GLZINK=1' /run/omacvm/host.env 2>/dev/null && gm=1
  go=0; [[ -e /run/omacvm/gl-zink-off ]] && go=1
  grec=""; (( gi )) && grec=$(ghostty_running "$(as_user head -c 200 "$RUN/omacvm/ghostty-gl" 2>/dev/null | head -1)" /proc)
  r=$(ghostty_line "$gi" /etc/glvnd/egl_vendor.d/10_omacvm.json /usr/local/lib/libEGL_omacvm.so.0 "$gm" "$go" "$grec")
  case ${r%%$'\t'*} in
    ok) ok "Ghostty" "${r#*$'\t'}" ;;
    warn) warn "Ghostty" "${r#*$'\t'}" ;;
    fail) bad "Ghostty" "${r#*$'\t'}" ;;
  esac
  e=$(as_user env LIBVA_DRIVER_NAME=$drv LIBVA_DRIVERS_PATH=/usr/local/lib/dri:/usr/lib/dri \
      vainfo --display drm 2>/dev/null | sed -n 's/^[[:space:]]*VAProfile\([A-Za-z0-9]*\)[[:space:]]*:[[:space:]]*VAEntrypointEncSlice$/\1/p' | tr '\n' ' ')
  if [[ -n $e ]]; then
    ok "video encoding" "the Mac's media engine: $e"
    check "WebRTC encoding" "Chrome, Brave: VA-API encoder features in their flags (missing: each start puts them back, or omacvm apply)" \
      python3 /usr/local/share/omacvm/app/guest/browser-video-encode.py "$U" check
  elif command -v vainfo >/dev/null; then skip "video encoding" "none offered (OmacVM.app older than the video encoding?)"; fi
  # The frozen screen of screenshots and the recording picker (hyprpicker -r -z): OmacVM's build
  # draws it once per display, the package's on every frame (app/guest/hyprpicker/build.sh).
  if hp=$(pacman -Q hyprpicker 2>/dev/null | awk '{ print $2 }') && [[ -n $hp ]]; then
    if [[ -x /usr/local/bin/hyprpicker && "$(cut -d' ' -f1-2 /var/lib/omacvm/hyprpicker 2>/dev/null)" == "$hp $(sha256sum /usr/local/bin/hyprpicker | awk '{ print $1 }')" ]]; then
      ok "screenshot freeze" "hyprpicker $hp, drawn only when it changes"
    else skip "screenshot freeze" "the package's hyprpicker, which draws every frame (omacvm apply builds OmacVM's; it needs the network)"; fi
  fi
  # The Mac's input methods (mac-ime, docs/adr/0043): OmacVM's Fcitx5 module
  # built for this Fcitx5, the port (from the VM's start), Fcitx5 using both.
  FEATURE=mac-ime
  ime=$(/usr/local/share/omacvm/ime/guest/install.sh "$U" --status 2>/dev/null || true)
  if [[ ${OMACVM_FEATURE_mac_ime:-off} == on ]]; then
    port=/dev/virtio-ports/org.omacvm.ime
    fpid=$(pgrep -u "$U" -x fcitx5 2>/dev/null | head -1 || true)
    if [[ ${ime%% *} != ok ]]; then bad "Mac input methods" "${ime#* }"
    elif [[ ! -e $port ]]; then
      skip "Mac input methods" "on from the VM's next start: shut it down, then start it again (OmacVM.app adds its port at the start)" human
    elif [[ -z $fpid ]]; then bad "Mac input methods" "Fcitx5 does not run (Omarchy's omarchy-fcitx5 service starts it with the desktop)"
    elif ! grep -qs libomacvmime "/proc/$fpid/maps"; then skip "Mac input methods" "Fcitx5 loads the module at its next start (log out and in once)" human
    elif ! ls -l "/proc/$fpid/fd" 2>/dev/null | grep -qF -- "$(readlink -f "$port")"; then
      bad "Mac input methods" "Fcitx5 did not open the port (journalctl --user -u omarchy-fcitx5 in the VM)"
    elif ! as_user systemctl --user show-environment 2>/dev/null | grep -qx 'GTK_IM_MODULE=fcitx'; then
      ok "Mac input methods" "${ime#* }; GTK apps get the caret from the next login"
    else ok "Mac input methods" "${ime#* }: an input method on the Mac types in Omarchy's text fields"; fi
  elif [[ ${ime%% *} == ok || $ime == *"older"* || $ime == *"built for"* ]]; then
    bad "Mac input methods" "off, but OmacVM's Fcitx5 module is still installed: omacvm apply"
  else skip "Mac input methods" "off (experimental: omacvm enable mac-ime)"; fi
  # Drag and drop of files from the Mac (drag-drop, docs/drag-and-drop.md): the
  # helper built, the port and the read-only share (from the VM's start), the
  # user service holding the port.
  FEATURE=drag-drop
  dnd=$(/usr/local/share/omacvm/drop/guest/install.sh "$U" --status 2>/dev/null || true)
  if [[ ${OMACVM_FEATURE_drag_drop:-off} == on ]]; then
    port=/dev/virtio-ports/org.omacvm.drop
    if [[ ${dnd%% *} != ok ]]; then bad "drag and drop" "${dnd#* }"
    elif [[ ! -e $port ]]; then
      skip "drag and drop" "on from the VM's next start: shut it down, then start it again (OmacVM.app adds its port and share at the start)" human
    elif ! findmnt -n -o OPTIONS /run/omacvm/drop 2>/dev/null | grep -q '^ro'; then
      bad "drag and drop" "the drop share is not mounted read-only at /run/omacvm/drop (systemctl status omacvm-drop-share)"
    elif ! as_user systemctl --user is-active -q omacvm-drop.service 2>/dev/null; then
      skip "drag and drop" "its service starts with the desktop (log in; journalctl --user -u omacvm-drop)" human
    else ok "drag and drop" "files dropped on the VM's window go into the app under the pointer, or into Downloads"; fi
  elif [[ ${dnd%% *} == ok || ${dnd%% *} == needed ]]; then
    bad "drag and drop" "off, but its helper or service is still installed: omacvm apply"
  else skip "drag and drop" "off (experimental: omacvm enable drag-drop)"; fi
  # A USB security key on the Mac (security-key, docs/security-key.md): the
  # relay installed, the port (from the VM's start), its service, and the HID
  # device it makes once the Mac's side is there.
  FEATURE=security-key
  fido=$(/usr/local/share/omacvm/fido/guest/install.sh --status 2>/dev/null || true)
  if [[ ${OMACVM_FEATURE_security_key:-off} == on ]]; then
    fstate=$(systemctl is-active omacvm-fido.service 2>/dev/null || true)
    if [[ ${fido%% *} != ok ]]; then bad "USB security key" "${fido#* }"
    elif [[ ! -e /dev/virtio-ports/org.omacvm.fido ]]; then
      skip "USB security key" "on from the VM's next start: shut it down, then start it again (OmacVM.app adds its port at the start)" human
    elif [[ $fstate == activating ]]; then warn "USB security key" "its relay is starting again (journalctl -u omacvm-fido)"
    elif [[ $fstate != active ]]; then bad "USB security key" "its relay does not run (journalctl -u omacvm-fido)"
    elif ! grep -qsx 'HID_NAME=Mac FIDO key' /sys/class/hidraw/hidraw*/device/uevent; then
      warn "USB security key" "the relay waits for the Mac's side (it comes with the VM's window in OmacVM.app)"
    else ok "USB security key" "the relay runs and the VM has its \"Mac FIDO key\"; a key on the Mac is taken when an app asks"; fi
  elif [[ ${fido%% *} == ok || ${fido%% *} == needed ]]; then
    bad "USB security key" "off, but its relay is still installed: omacvm apply"
  else skip "USB security key" "off (experimental: omacvm enable security-key)"; fi
  FEATURE="" ;;
esac

section "Speed and safety"
FEATURE=thp-kernel
k=$(uname -r)
[[ -n $THP_KERNEL ]] || { [[ $k == *thp* ]] && THP_KERNEL=on || THP_KERNEL=off; }
if [[ $k == *thp* && $THP_KERNEL == off ]]; then bad "kernel" "$k: the memory-optimized kernel is off but still running (reboot)"
elif [[ $k == *thp* ]]; then ok "kernel" "$k (memory-optimized: THP + MGLRU)"
elif [[ $THP_KERNEL == off ]]; then ok "kernel" "$k (Arch Linux ARM's own; memory-optimized kernel not chosen)"
elif ! command -v grub-mkconfig >/dev/null; then skip "kernel" "$k (the memory-optimized kernel needs GRUB)"
else bad "kernel" "$k: not the memory-optimized kernel yet (reboot after omacvm apply?)"; fi
thp=$(sed -n 's/.*\[\(.*\)\].*/\1/p' /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)
if [[ $thp == always || $thp == madvise ]]; then ok "transparent huge pages" "$thp"
elif [[ $k == *thp* ]]; then bad "transparent huge pages" "${thp:-unavailable}"
else skip "transparent huge pages" "${thp:-not in this kernel} (part of the memory-optimized kernel)"; fi
lru=$(cat /sys/kernel/mm/lru_gen/enabled 2>/dev/null)
if [[ -n $lru && $lru != 0x0000 ]]; then ok "MGLRU" "$lru"
elif [[ $k == *thp* ]]; then bad "MGLRU" "${lru:-unavailable}"
else skip "MGLRU" "${lru:-not in this kernel} (part of the memory-optimized kernel)"; fi
FEATURE=""
# OmacVM.app: what Linux frees leaves QEMU's footprint in 256 KiB blocks (memory/guest/90-omacvm-mm.tmpfiles).
# That is the footprint, not memory back to the Mac: 3.2.11's QEMU keeps holding those pages (ADR 0059).
if [[ $TYPE == app ]]; then
  o=$(cat /sys/module/page_reporting/parameters/page_reporting_order 2>/dev/null)
  if [[ -z $o ]]; then skip "free page reporting" "this kernel has no free page reporting"
  elif [[ $o == 6 ]]; then ok "free page reporting" "freed memory leaves QEMU's footprint in 256 KiB blocks and up"
  elif [[ $o == 9 ]]; then warn "free page reporting" "freed memory leaves QEMU's footprint only in 2 MiB blocks (Update VM / omacvm apply sets 256 KiB)"
  elif [[ $o == -1 ]]; then warn "free page reporting" "the balloon has not started free page reporting yet (Update VM / omacvm apply sets 256 KiB)"
  else warn "free page reporting" "freed memory leaves QEMU's footprint in blocks of order $o, not 256 KiB (Update VM / omacvm apply sets it)"; fi
fi
# zram: OmacVM's cap, or who sets more (#746: Omarchy 4.5's own file was read after OmacVM's).
zd="" zb=""
read -r zd zb < <(swapon --show=NAME,SIZE --bytes --noheadings 2>/dev/null | awk '/zram/ { print $1, $2; exit }')
[[ -n $zd && -r /sys/block/${zd##*/}/disksize ]] && zb=$(cat "/sys/block/${zd##*/}/disksize")
zo=0; [[ -s /etc/systemd/zram-generator.conf.d/95-omacvm.conf ]] && zo=1
r=$(zram_line "$zb" "$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo)" "$(zram_decider /)" "$zo")
case ${r%%$'\t'*} in
  ok) ok "zram swap" "${r#*$'\t'}" ;;
  warn) warn "zram swap" "${r#*$'\t'}" ;;
  *) bad "zram swap" "${r#*$'\t'}" ;;
esac
# The VM's disk without an I/O scheduler (#778: Omarchy 4.5's rule sets kyber on every disk).
# The root file system's disk: up from its device (a partition, also under device-mapper) to the
# entry of type disk.
dk=$(lsblk -nrso NAME,TYPE "$(findmnt -no SOURCE / 2>/dev/null | sed 's/\[.*//')" 2>/dev/null | awk '$2 == "disk" { print $1; exit }')
r=$(disk_sched_line / "$dk")
case ${r%%$'\t'*} in
  ok) ok "disk scheduler" "${r#*$'\t'}" ;;
  warn) warn "disk scheduler" "${r#*$'\t'}" ;;
  *) skip "disk scheduler" "${r#*$'\t'}" ;;
esac
# The home disk of a VM built with one (omacvm build --home-gb); no line without it.
hd=$(lsblk -dnpo NAME,SERIAL 2>/dev/null | awk '$2 == "omacvm-home" { print $1; exit }')
if [[ -n $hd ]]; then
  read -r hsrc hfs hopt < <(findmnt -no SOURCE,FSTYPE,OPTIONS /home 2>/dev/null)
  read -r hf hs < <(df --output=avail,size --block-size=1 /home 2>/dev/null | tail -n 1)
  r=$(home_disk_line "$hd" "$hsrc" "$hfs" "$hopt" "$(ls /home >/dev/null 2>&1 && echo 1)" "${hf:-0}" "${hs:-0}")
  case ${r%%$'\t'*} in
    ok) ok "home disk" "${r#*$'\t'}" ;;
    warn) h=""; [[ $r == *"Home disk ›"* ]] && h=human   # only the person can make it larger
      warn "home disk" "${r#*$'\t'}" "$h" ;;
    *) bad "home disk" "${r#*$'\t'}" ;;
  esac
fi
if command -v grub-mkconfig >/dev/null; then
  if ! command -v snapper >/dev/null; then bad "bootable snapshots" "snapper is not installed (pacman -S snapper)"
  elif ! systemctl is-active -q grub-btrfsd; then bad "bootable snapshots" "grub-btrfsd is not running"
  elif [[ ! -s /boot/grub/grub-btrfs.cfg ]] && btrfs subvolume list -s / 2>/dev/null | grep -q .; then
    bad "bootable snapshots" "no snapshots menu in GRUB: it finds no kernel with an initramfs (omacvm apply)"
  else ok "bootable snapshots" "grub-btrfsd, snapshots menu in GRUB"; fi
fi
# What the VM frees goes back to the Mac (guest/disk-space.sh).
d=""
[[ ,$(findmnt -no OPTIONS / 2>/dev/null), == *,discard[,=]* ]] && d="discard"
systemctl is-enabled -q fstrim.timer 2>/dev/null && d="${d:+$d, }weekly trim"
n=$(sed -n 's/^NUMBER_LIMIT="\([0-9]*\)"$/\1/p' /etc/snapper/configs/root 2>/dev/null)
if [[ -z $d ]]; then bad "freeing disk space" "nothing trims: deleted files keep their space (omacvm apply)"
elif [[ $n == 5 && ! -e /var/lib/omacvm/update-snapshots ]]; then warn "freeing disk space" "$d; 5 update snapshots keep deleted system files (omacvm apply keeps fewer)"
else ok "freeing disk space" "$d${n:+; $n update snapshots}"; fi
# Omarchy's update stops under 10 GiB free on / (omarchy-update-requires-free-space,
# the same in Omarchy 4.0 and 4.5): the same measure and limit here, said first.
FREE_MIN=$((10 * 1024 * 1024 * 1024))
avail=$(df --output=avail --block-size=1 / 2>/dev/null | tail -n 1 | tr -d ' ')
if [[ $avail =~ ^[0-9]+$ ]]; then
  gib=$(awk -v b="$avail" 'BEGIN { printf "%.1f", b / 1073741824 }')
  if (( avail < FREE_MIN )); then
    # A home on its own disk (hd, the "home disk" line) holds none of this space.
    [[ -n ${hd:-} ]] && tip="" || tip="delete files in your home you no longer need, or "
    warn "free space" "$gib GiB free on /, Omarchy's update needs 10 GiB: ${tip}give the VM a larger disk (VM window, Disk › Change… with the VM shut down)" human
  else ok "free space" "$gib GiB free on /"; fi
fi
# The desktop user's runtime folder (/run/user/UID), a tmpfs of 10 % of the
# VM's memory: when it is full, Hyprland and apps that draw through shared
# memory there die of SIGBUS (2026-10-19: OmacVM.app's hyprpicker up to 3.1.24
# left 3 files per display per screenshot there).
read -r rp rsz < <(df -h --output=pcent,size "$RUN" 2>/dev/null | awk 'NR == 2 { sub("%", "", $1); print $1, $2 }')
if [[ ${rp:-} =~ ^[0-9]+$ ]]; then
  hl=$(find "$RUN" -maxdepth 1 -type f -name '.hyprpicker_*' 2>/dev/null | wc -l)
  if (( rp > 80 )); then
    h="a restart empties it"
    (( hl > 0 )) && [[ $TYPE == app ]] && h="Update VM (omacvm apply) removes its $hl screenshot leftovers, a restart empties it"
    warn "runtime folder" "$rp % of $rsz full ($RUN): apps die when it is full; $h"
  else ok "runtime folder" "$rp % of $rsz used"; fi
fi
if ufw status 2>/dev/null | grep -q "omacvm: ssh from the Mac"; then ok "SSH from the Mac" "firewall rule"
else bad "SSH from the Mac" "no OmacVM firewall rule"; fi

section "Choices"
FEATURE=no-idle-lock
if [[ $NO_IDLE_LOCK == on ]]; then
  if [[ -f $H/.local/state/omarchy/indicators/stay-awake ]]; then ok "screensaver and lock disabled" "the Mac's lock protects the VM"
  else bad "screensaver and lock disabled" "chosen, but Omarchy's Stay Awake is not set"; fi
else ok "screensaver and lock" "Omarchy's own, after idle"; fi
# Omarchy's lock after an unlock: omarchy-mac 4.0.x with Quickshell 0.3.2
# keeps "locked" true after the first unlock, and its lock call then does
# nothing until the shell restarts (omacom/omarchy-mac#738). The status shows
# it: locked, but not requested, sessionLocked or secure (a fixed Omarchy
# reads locked afresh). Its last line: without a locale Qt warns first.
st=$(as_user omarchy-shell lock status 2>/dev/null | tail -n 1)
if [[ $st == *'"locked":true'* && $st != *'"requested":true'* && $st != *'"sessionLocked":true'* && $st != *'"secure":true'* ]]; then
  warn "Omarchy's lock" "does not lock again since the last unlock (lock key, idle lock), Omarchy's bug (omacom/omarchy-mac#738): run omarchy-restart-shell in a terminal" human
fi
FEATURE=autologin
# As SDDM does it, whoever wrote the file (the Mac's omacvm check fixes OmacVM's record to match).
# Run with bash -s from the Mac: the VM's copy (an older one has OmacVM's own file only).
if [[ -f /usr/local/share/omacvm/guest/autologin.sh ]]; then
  source /usr/local/share/omacvm/guest/autologin.sh
  if declare -F autologin_user >/dev/null; then al=$(autologin_user); alb=$(autologin_by); else al=$(sddm_autologin_user); alb=SDDM; fi
else al=""; alb=SDDM; [[ -f /etc/sddm.conf.d/20-omacvm-autologin.conf ]] && al=$U; fi
if [[ -n $al ]]; then ok "autologin" "on: $alb logs $al in"
else
  ok "autologin" "off"
  # Omarchy's login screen sends SDDM's last user's name (#837); the VM's copy
  # of autologin.sh before 3.5.2 cannot tell.
  if declare -F sddm_last_user >/dev/null && [[ -d /var/lib/sddm && $alb == SDDM ]]; then
    lu=$(sddm_last_user)
    sddm_is_user "$lu" || warn "login screen" "names no user (SDDM's last user: ${lu:-none}): Omarchy's login screen sends an empty user name, so no password works; Update VM in OmacVM.app sets it to user $U"
  fi
fi
FEATURE=mac-clock
if [[ $MAC_CLOCK == on ]]; then
  f=$(jq -r '.bar.layout.right[-1] | select(.id == "omarchy.clock") | .format' "$H/.config/omarchy/shell.json" 2>/dev/null)
  if [[ -n $f ]]; then ok "the Mac's clock" "far right, $f"
  elif [[ -s $H/.local/state/omacvm/pending-clock ]]; then bad "the Mac's clock" "set at the next login"
  else bad "the Mac's clock" "not at the far right of the bar (omacvm apply)"; fi
else skip "the Mac's clock" "off (chosen at setup): Omarchy's own clock"; fi

FEATURE=x86-apps
x86=$(/usr/local/share/omacvm/x86/guest/install.sh --status 2>/dev/null)
if [[ ${OMACVM_FEATURE_x86_apps:-off} == on ]]; then
  if [[ ${x86%% *} != ok ]]; then bad "x86 apps" "${x86#* }"
  elif ! /usr/local/share/omacvm/x86/guest/install.sh --test; then bad "x86 apps" "${x86#* }, but a test x86_64 program does not run"
  else ok "x86 apps" "${x86#* }"; fi
elif [[ $x86 == "needed qemu-user's x86_64 rule is still held back"* ]]; then bad "x86 apps" "off, but ${x86#* }"
elif [[ -n $x86 && ${x86%% *} != off && $x86 != *"not OmacVM's"* ]]; then bad "x86 apps" "off, but OmacVM's box64 is still installed: omacvm apply"
else skip "x86 apps" "off (omacvm enable x86-apps: x86_64 programs through box64)"; fi
FEATURE=""

section "Omanotch"
FEATURE=omanotch
if [[ $OMANOTCH == off ]]; then
  if user_active notchcast.service || pgrep -u "$U" -x notchcast >/dev/null || connected_to "$HOST" 47811; then
    bad "Omanotch" "off, but notchcast runs and talks to the Mac: omacvm apply"
  elif [[ $(systemctl --global is-enabled omacvm-omanotch.service 2>/dev/null) == enabled ]]; then
    bad "Omanotch" "off, but queued to install at the next login: omacvm apply"
  else skip "Omanotch" "off (chosen at setup)"; fi
elif [[ $OMANOTCH == on && ! -x $H/.local/bin/notchcast ]]; then
  if [[ -f /etc/systemd/user/omacvm-omanotch.service ]]; then bad "Omanotch" "chosen, not installed yet: it installs at the next login"
  else bad "Omanotch" "chosen, not set up (omacvm enable omanotch)"; fi
elif [[ $TYPE == app ]] && grep -qs '^OMACVM_FULLPANEL=' /run/omacvm/host.env; then
  # OmacVM.app's FullPanel start (#339): the VM's full screen covers the
  # strip and its bar sits there itself; notchcast stays off for this boot.
  if user_active notchcast.service || pgrep -u "$U" -x notchcast >/dev/null || connected_to "$HOST" 47811; then
    bad "Omanotch" "notchcast runs on a start with full screen including notch: it would stream a second bar (omacvm apply brings the unit that stays off)"
  else ok "Omanotch" "not needed (full screen including notch): notchcast idle until the next start with the notch via Omanotch"; fi
  st=$(as_user omarchy-shell notchbar state 2>/dev/null | shell_json)
  fp=$(jq -r '.fullpanel // empty' <<<"$st" 2>/dev/null)
  bars=$(jq -r '[.bars[]? | select(.[1] == "fullpanel") | "\(.[0]) (\(.[3]) px)"] | join(", ")' <<<"$st" 2>/dev/null)
  case $fp in
    strip) ok "full screen" "including notch: the bar sits in the strip beside the notch on ${bars:-the built-in display}" ;;
    waiting) skip "full screen" "including notch: the bar waits for full screen on the MacBook's display (windowed now, or macOS kept the window below the notch: omacvm check on the Mac says)" ;;
    off) bad "full screen" "including notch this start, but the bar is Omanotch's older one or did not read host.env (omacvm apply, then omarchy-restart-shell)" ;;
    *) skip "full screen" "including notch: the bar does not answer (is the Omarchy shell running? is Omanotch's bar the one in use?)" ;;
  esac
elif systemctl --user -M "$U@" list-unit-files notchcast.service 2>/dev/null | grep -q notchcast; then
  if connected_to "$HOST" 47811; then ok "Omanotch" "streaming the bar to the Mac"
  elif [[ $TYPE == app ]]; then bad "Omanotch" "notchcast is not connected to $HOST:47811 (is Omanotch running on the Mac, and new enough for OmacVM.app? omacvm check on the Mac says$(restart_hint port))"
  else bad "Omanotch" "notchcast is not connected to $HOST:47811 (Omanotch on the Mac serves one VM at a time: is it running, or is another VM connected?)"; fi
  # The hidden NOTCH output sits on the built-in display (OmacVM.app: right
  # above it), and the bar parked under the strip is that display's (else the
  # MacBook shows two bars). OmacVM.app with external displays says which
  # output that is.
  b=$(cat "$RUN/omacvm/builtin" 2>/dev/null || echo Virtual-1)
  mons=$(as_user hyprctl monitors all -j 2>/dev/null)
  at() { jq -r --arg n "$1" '.[] | select(.name == $n) | "\(.x),\(.y),\(.width)"' <<<"$mons" 2>/dev/null; }
  st=$(as_user omarchy-shell notchbar state 2>/dev/null | shell_json)
  parked=$(jq -r '.parked' <<<"$st" 2>/dev/null); pscreen=$(jq -r '.screen' <<<"$st" 2>/dev/null)
  if [[ -z $(at NOTCH) || -z $(at "$b") ]]; then skip "notch display" "no NOTCH or $b output now"
  elif ! spot=$(notch_spot "$mons" "$b" "$TYPE") || [[ -z $spot ]]; then
    bad "notch display" "NOTCH is not on $b, the built-in display, nor right above it (journalctl --user -u notchcast)"
  elif [[ $parked == true && $pscreen != "$b" ]]; then bad "notch display" "the bar on $pscreen is parked, not $b's: two bars on the MacBook"
  elif beat=$(tr -cd 0-9 2>/dev/null < "$H/.local/state/omanotch/beat") &&
       [[ $parked != true && -n $beat && $(cut -d' ' -f1 "$H/.local/state/omanotch/park" 2>/dev/null) == 1 ]] &&
       (( $(date +%s%3N) - beat < 15000 )); then
    bad "notch display" "the strip shows the bar but $b's own bar is not parked: two bars on the MacBook (omarchy-restart-shell)"
  elif [[ $(cut -d' ' -f1 "$H/.local/state/omanotch/park" 2>/dev/null) == 1 && -n $beat ]] &&
       (( $(date +%s%3N) - beat < 15000 )) &&
       [[ $(as_user hyprctl layers -j 2>/dev/null | jq --arg n "$b" --argjson m "$(jq -c --arg n "$b" '.[] | select(.name == $n)' <<<"$mons" 2>/dev/null || echo null)" \
            '[(.[$n].levels // {})[][] | select(.namespace == "omarchy-bar" and .h >= 8 and $m != null
              and .y < $m.y + $m.height / $m.scale and .y + .h > $m.y)] | length' 2>/dev/null) -gt 0 ]]; then
    # What Hyprland composites, whatever the bar says about itself.
    bad "notch display" "the strip shows the bar and a bar is also on $b: two bars on the MacBook (omarchy-restart-shell)"
  else ok "notch display" "$b$([[ $spot == above ]] && echo ", NOTCH right above it")$([[ $parked == true ]] && echo ", its bar in the strip")"; fi
  # Omarchy 4.5 (#760): the strip's workspaces come from the bar copy's own
  # widget; one there with the patch that does not load (notch_ws_unloaded).
  if notch_ws_unloaded "$st" "$H/.config/omarchy/plugins/$U.bar/widgets/Workspaces.qml"; then
    warn "NOTCH workspaces" "the bar copy's widgets/Workspaces.qml does not load (the shell's log has 'omanotch: NOTCH workspaces'): the strip shows the NOTCH output's own workspaces. Delete ~/.config/omarchy/plugins/\$USER.bar, then repair Omanotch to make it again"
  fi
else skip "Omanotch" "not installed (omacvm enable omanotch, on a MacBook with a notch)"; fi
# Its copies of Omarchy's bar and background follow Omarchy's updates
# (src/omanotch/guest/copies.py; WARN: kept as they are, and why).
if [[ $OMANOTCH != off && -f $H/.local/lib/omanotch/copies.py ]]; then
  while IFS=$'\t' read -r cst cname cdetail; do
    case $cst in ok) ok "$cname" "$cdetail" ;; warn) warn "$cname" "$cdetail" ;; esac
  done < <(as_user python3 "$H/.local/lib/omanotch/copies.py" --check 2>/dev/null)
fi

section "Control centre"
FEATURE=control-centre
if [[ $CONTROL == on ]]; then
  check "omacvm" "/usr/local/bin/omacvm opens the control centre" test -x /usr/local/bin/omacvm
  # OmacVM's own copy (control/vendor), checked as shipped and loaded once (nothing written).
  if tx=$(python3 -I /usr/local/share/omacvm/control/omacvm_cc/vendor.py --check 2>&1); then ok "Textual" "$tx"
  else bad "Textual" "$(tail -n1 <<<"$tx" | cut -c1-200): omacvm shows plain text and offers a repair from the Mac"; fi
  check "checks for it" "omacvm-check.socket" systemctl is-active -q omacvm-check.socket
  if grep -q '"omacvm": {' "$H/.config/omarchy/extensions/omarchy-menu.jsonc" 2>/dev/null; then ok "Omarchy menu" "OmacVM row"
  else bad "Omarchy menu" "no OmacVM row in ~/.config/omarchy/extensions/omarchy-menu.jsonc (omacvm apply)"; fi
  layout=$(jq -r '[.bar.layout[]?[]?.id] | join(" ")' "$H/.config/omarchy/shell.json" 2>/dev/null)
  if [[ " $layout " == *" omacvm.control "* ]]; then ok "bar item" "omacvm.control"
  elif grep -qx omacvm.control "$H/.local/state/omacvm/pending-plugins" 2>/dev/null; then bad "bar item" "queued, not enabled yet ($(queued_when))"
  else skip "bar item" "omacvm.control is not in the bar (Omarchy's bar settings add it back)"; fi
else skip "control centre" "off (on the Mac: omacvm enable control-centre)"; fi

(( TSV )) && exit $(( fails ? 1 : 0 ))
echo
(( fails )) && { echo "$fails check(s) failed"; exit 1; }
echo "all checks passed"
