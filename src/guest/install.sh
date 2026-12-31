#!/bin/bash
# OmacVM, guest side: everything that makes Omarchy feel native in an
# OmacVM.app VM on a Mac. Run as root inside the VM from a copy of this
# repository's src/ (apply.sh puts it in /usr/local/share/omacvm):
#   guest/install.sh --user NAME --keyboard "LAYOUT [VARIANT]" [--vm-type app]
#                    [--feature NAME=on|off]... [--clock-format-b64 FMT]
#                    [--vm-name-b64 NAME] [--only F,...] [--strict F,...|all]
#                    [--graphics opengl|vulkan] [--kernel-new build|keep]
# Features: the list in ../features.tsv (bridge, wallpaper, gestures, scroll-momentum,
# omanotch, mac-clock, camera, no-idle-lock, autologin, thp-kernel, battery, logo-light, external-brightness,
# control-centre, fast-network, chromium-video, youtube-vp9, gpu-compute, vulkan, x86-apps, touch-id, mac-ime,
# drag-drop, security-key, mission-control, fewer-animations) with its defaults; a feature
# needing another one is off without it. Choices are kept in /etc/omacvm/env,
# so a later run without --feature keeps them.
# --vm-type: app (OmacVM.app), the only one; anything else stops (exit 2):
# 3.4.0 retired Parallels, UTM and VMware Fusion.
# --vm-name-b64: the VM's name in its app, base64 (kept in /etc/omacvm/env): the
# gestures daemon says it, so the Mac tells two VMs of one app apart.
# Idempotent: run it again after an update of this repository.
# --only F,...: installs only these features' parts again (a repair); the
# system steps are skipped. --strict F,...|all: a part of these features that
# could not be set up fails the run (exit 1, after the other parts); without
# it, such a part is only logged.
# Exit 5: a move to Omarchy 4.5 stopped here before its package switch was
# done (guest/omarchy-move.sh pending): nothing was set up. The move's own
# apply passes OMACVM_MOVE_RUN=1 and gets exit 0 then.
# --graphics (OmacVM.app): what the VM's Graphics setting gives it on this Mac
# (the Mac decides Automatic); vulkan builds its Venus driver ahead of the
# start that gets Vulkan. Kept in /etc/omacvm/env.
# --kernel-new: a memory-optimized kernel the VM has already, and Arch Linux
# ARM has a newer one: build it, or keep the one the VM has (the default; the
# Mac asks first: omacvm apply/update, OmacVM.app's Update VM). A VM without
# it yet builds it when the feature goes on.
# Needs, for the bridge, the token from the Mac in ~/.config/omacvm-bridge/token.
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
U=""; KB="us"; TYPE=app; CLOCK_FMT=""; NAME64=""; ONLY=""; STRICT=""; SOFT=(); GRAPHICS=""; KERNEL_NEW=keep
FEATURES=(); declare -A F=() NEEDS=() SET=()
while IFS=$'\t' read -r name def _ _ needs _; do
  [[ -z $name || $name == \#* ]] && continue
  FEATURES+=("$name"); NEEDS[$name]=$needs
  [[ $def == on ]] && F[$name]=on || F[$name]=off   # "notch", "laptop": the Mac decides (build.sh, omacvm)
done < "$R/features.tsv"
while (( $# )); do
  case $1 in
    --user) U=$2; shift 2 ;;
    --keyboard) KB=$2; shift 2 ;;
    --vm-type) TYPE=$2; shift 2 ;;
    --clock-format-b64) CLOCK_FMT=$(base64 -d <<<"$2"); shift 2 ;;
    --vm-name-b64) NAME64=$2; shift 2 ;;
    --feature) f=${2%%=*} v=${2#*=}
               # idle-lock was renamed no-idle-lock in 3.0.1, on and off the other way round.
               if [[ $f == idle-lock ]]; then f=no-idle-lock; case $v in on) v=off ;; off) v=on ;; esac; fi
               SET[$f]=$v; shift 2 ;;
    --only) ONLY=",$2,"; shift 2 ;;
    --graphics) [[ $2 == opengl || $2 == vulkan ]] || { echo "guest/install.sh: --graphics opengl|vulkan" >&2; exit 2; }
                GRAPHICS=$2; shift 2 ;;
    --strict) STRICT=",$2,"; shift 2 ;;
    --kernel-new) [[ $2 == build || $2 == keep ]] || { echo "guest/install.sh: --kernel-new build|keep" >&2; exit 2; }
                  KERNEL_NEW=$2; shift 2 ;;
    *) sed -n '5,7s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
  esac
done
[[ -n $U ]] && id "$U" >/dev/null || { echo "guest/install.sh: --user must be the desktop user" >&2; exit 2; }
# ---- the time zone service from before (src/tests/timezone.sh runs this block) ----
# Up to 3.9.0 it ran the Bridge client in this copy, which now needs
# omacvm-bridge-http. The one here runs the installed client, so it goes in
# before anything below can stop or leave the Bridge out (--only).
TZ_AGENT=/usr/local/bin/omacvm-timezone
if [[ -e $TZ_AGENT ]] && ! cmp -s "$R/bridge/guest/omacvm-timezone" "$TZ_AGENT"; then
  install -m755 "$R/bridge/guest/omacvm-timezone" "$TZ_AGENT"
  systemctl try-restart omacvm-timezone.service || true
fi
# ---- end of the time zone service from before ----
# The move to Omarchy 4.5 runs (guest/omarchy-move.sh, its journal and lock):
# nothing of this meanwhile, it changes the same packages and files.
MV=${OMACVM_MOVE_DIR:-/var/lib/omacvm/move-4.5}
if [[ $(cat "$MV/state" 2>/dev/null) == running && -e $MV/lock ]] && ! flock -n "$MV/lock" true 2>/dev/null; then
  echo "guest/install.sh: the move to Omarchy 4.5 runs in this VM; try again when it is done" >&2
  exit 3
fi
# The move stopped before its package switch was done (a Resume's Update VM
# runs first): no package may change (features install and remove some,
# gbm-guard puts some back, pacman's lock would go), else a switch Resume
# can finish turns into one only Undo can. Nothing of this now: the move's
# own Update VM after the switch does it all (guest/omarchy-move.sh pending).
# The move's own apply (OMACVM_MOVE_RUN=1) goes on (exit 0); any other one
# fails (exit 5), so apply records no part of this OmacVM as installed.
if why=$("$R/guest/omarchy-move.sh" pending 2>/dev/null); then
  echo "OmacVM: $why"
  if [[ ${OMACVM_MOVE_RUN:-} == 1 ]]; then
    echo "OmacVM: the VM side waits for the move (its Update VM after the switch sets it up)"
    exit 0
  fi
  echo "guest/install.sh: nothing was set up: the move to Omarchy 4.5 is not finished in this VM; Resume or Undo it in OmacVM.app" >&2
  exit 5
fi
log() { LAST_STEP=$*; printf '\033[1;32m==>\033[0m %s\n' "$*"; }
# A run that stops says where (apply shows it as what failed).
# One EXIT trap for everything that must run at the end.
LAST_STEP="the start"; REPORTED=""; GBM_GUARD=0
on_exit() {
  local rc=$?
  # The desktop's graphics (GBM) must open after this run as they did before
  # (guest/gbm-guard puts back packages that broke them; a black screen
  # otherwise at the next start).
  if (( GBM_GUARD )) && ! "$R/guest/gbm-guard" end; then
    (( rc )) || { echo "guest/install.sh: failed during: the graphics check (GBM)" >&2; REPORTED=1; rc=1; }
  fi
  (( rc == 0 || rc == 2 )) || [[ -n $REPORTED ]] || echo "guest/install.sh: failed during: $LAST_STEP" >&2
  exit "$rc"
}
trap on_exit EXIT
# want FEATURE: this run installs that feature's part (all of them, or --only).
want() { [[ -z $ONLY || $ONLY == *",$1,"* ]]; }
system() { [[ -z $ONLY ]]; }   # the steps that are no feature's
# not_set_up FEATURE TEXT: a part that did not install; logged, and with
# --strict it fails the run at the end.
not_set_up() { log "$2: not set up (see above)"; SOFT+=("$1"); }
read -r layout variant <<<"$KB"
H=$(getent passwd "$U" | cut -d: -f6)
# Everything in the user's home is written as the user (a link the user put
# there must not point root's writes at a system file).
source "$R/guest/home-files.sh"
user_ctl() { systemctl --user -M "$U@" "$@"; }
# A command in the desktop user's session (Hyprland, Omarchy's environment).
in_session() {
  local run; run=/run/user/$(id -u "$U")
  sudo -u "$U" env HOME="$H" XDG_RUNTIME_DIR="$run" WAYLAND_DISPLAY=wayland-1 \
    HYPRLAND_INSTANCE_SIGNATURE="$(ls -t "$run/hypr" 2>/dev/null | head -1)" \
    bash -c 'source /usr/share/omarchy/default/bash/env-bootstrap 2>/dev/null; exec "$@"' _ "$@"
}
# Updated bar widgets load in a new shell: restarted once at the end.
restart_shell_later() { home_mkdir "$H/.local/state/omacvm"; home_put "$H/.local/state/omacvm/restart-shell" < /dev/null; }
# The running Omarchy shell (quickshell -p <OMARCHY_PATH>/shell) finds the
# Bridge's night light toggle in OmacVM's folder (omacvm_vm.lua's
# OMARCHY_OVERRIDES, ahead of Omarchy's bin) on its own PATH. No shell: true
# (the next one starts with Hyprland's PATH).
shell_runs_overrides() {
  local p pa w
  p=$(pgrep -u "$U" -f '(^|/)(quickshell|qs) (.* )?-p [^ ]+/shell( |$)' | head -n 1)
  [[ -n $p ]] || return 0
  pa=$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^PATH=//p')
  w=$(PATH=$pa; command -v omarchy-toggle-nightlight 2>/dev/null)
  [[ $w == "$OMARCHY_OVERRIDES/omarchy-toggle-nightlight" ]]
}
# A script of OmacVM's as the desktop user (its user units, Omarchy's shell).
user_script() { sudo -u "$U" env XDG_RUNTIME_DIR="/run/user/$(id -u "$U")" bash "$@"; }
# The desktop session: down, busy, locked or open (guest/session-lock.sh).
session_state() { user_script "$R/guest/session-lock.sh" 2>/dev/null || true; }
# Locked, or the shell does not answer: nothing written in the plugins folder (off.sh).
session_locked() { local s; s=$(session_state); [[ $s == locked || $s == busy ]]; }
# What off means for the features with a part in the VM that talks to the Mac.
ROOT=""
source "$R/guest/off.sh"
# A job an earlier apply left to run after the unlock never works beside this
# one: it stops (guest/restart-shell.sh --retire), and the end of this run
# starts one again with what both owe.
user_script "$R/guest/restart-shell.sh" --retire 2>/dev/null || true

# Earlier choices, then this run's.
ENV=/etc/omacvm/env
source "$R/guest/autologin.sh"
AUTOLOGIN_CONF=$OMACVM_AUTOLOGIN_CONF
# Set up before choices were kept, or by someone else (an Omarchy install, a
# migration): SDDM (greetd on Omarchy 4.6) logs someone in.
[[ -n $(autologin_user) ]] && F[autologin]=on
[[ -x $H/.local/bin/notchcast ]] && F[omanotch]=on
[[ $NAME64 =~ ^[A-Za-z0-9+/=]*$ ]] || { echo "guest/install.sh: --vm-name-b64: not base64" >&2; exit 2; }
if [[ -r $ENV ]]; then
  [[ -n $NAME64 ]] || NAME64=$(sed -n 's/^OMACVM_VM_NAME_B64=//p' "$ENV" | tail -1)
  [[ -n $GRAPHICS ]] || GRAPHICS=$(sed -n 's/^OMACVM_GRAPHICS=//p' "$ENV" | tail -1)
  # scroll-momentum was called glide in the experiment: keep an old VM's choice.
  v=$(sed -n "s/^OMACVM_FEATURE_glide=//p" "$ENV" | tail -1); [[ -n $v ]] && F[scroll-momentum]=$v
  # idle-lock before 3.0.1: off is no-idle-lock on.
  v=$(sed -n "s/^OMACVM_FEATURE_idle_lock=//p" "$ENV" | tail -1)
  case $v in on) F[no-idle-lock]=off ;; off) F[no-idle-lock]=on ;; esac
  for f in "${FEATURES[@]}"; do
    v=$(sed -n "s/^OMACVM_FEATURE_${f//-/_}=//p" "$ENV" | tail -1)
    [[ -n $v ]] && F[$f]=$v
  done
fi
for f in ${ONLY//,/ } ${STRICT//,/ }; do
  [[ $f == all || -n ${F[$f]+x} ]] || { echo "guest/install.sh: --only/--strict: unknown feature '$f'" >&2; exit 2; }
done
for f in "${!SET[@]}"; do
  [[ -n ${F[$f]+x} && ${SET[$f]} =~ ^(on|off)$ ]] || { echo "guest/install.sh: --feature $f=${SET[$f]}: unknown" >&2; exit 2; }
  F[$f]=${SET[$f]}
done
for f in "${FEATURES[@]}"; do
  n=${NEEDS[$f]}; [[ $n == - || -z $n ]] && continue
  [[ ${F[$n]} == on ]] || F[$f]=off
done

# Where its Mac is: QEMU's user network always puts the Mac at 10.0.2.2.
[[ $TYPE == app ]] || { echo "guest/install.sh: OmacVM 3.4.0 retired Parallels, UTM and VMware Fusion: --vm-type app (OmacVM.app) only" >&2; exit 2; }
HOST=10.0.2.2
{
  printf 'OMACVM_VM_TYPE=%s\nOMACVM_HOST=%s\nOMACVM_USER=%s\n' "$TYPE" "$HOST" "$U"
  [[ -z $NAME64 ]] || printf 'OMACVM_VM_NAME_B64=%s\n' "$NAME64"
  [[ $TYPE != app || -z $GRAPHICS ]] || printf 'OMACVM_GRAPHICS=%s\n' "$GRAPHICS"
  for f in "${FEATURES[@]}"; do printf 'OMACVM_FEATURE_%s=%s\n' "${f//-/_}" "${F[$f]}"; done
} | install -Dm644 /dev/stdin "$ENV"
log "$TYPE VM, the Mac is $HOST"
log "features: $(for f in "${FEATURES[@]}"; do printf '%s=%s ' "$f" "${F[$f]}"; done)"

# A VM from a prebuilt image of OmacVM 2.5 or 2.6: first boot left absolute
# links into the image's placeholder home (Omarchy's wallpaper: a black desktop).
OLD=$(sed -n 's/^OMACVM_PREBUILT_USER=//p' /var/lib/omacvm/prebuilt/image 2>/dev/null || true)
if system && [[ $OLD =~ ^[a-z_][a-z0-9_-]*$ && $OLD != "$U" && ! -e /home/$OLD ]]; then
  n=0
  while IFS= read -r -d '' l; do
    t=$(readlink "$l"); home_run ln -sfn "$H${t#/home/$OLD}" "$l"; n=$((n + 1))
  done < <(find "$H" -xdev -type l \( -lname "/home/$OLD" -o -lname "/home/$OLD/*" \) -print0 2>/dev/null)
  if (( n )); then log "links from the prebuilt image: $n now point into $H (the wallpaper shows after the next login)"; fi
fi
# Omarchy's default keyring (no password), which VMs from older prebuilt
# images lack: Chromium would ask for a keyring password at its first start.
if system && ! "$R/guest/default-keyring.sh" status "$H" >/dev/null; then
  log "keyring: $("$R/guest/default-keyring.sh" setup "$U" "$H" 2>&1 || true)"
fi
# Qt 6.12's QtQuick has a Color of its own, which hides Omarchy's shell colours:
# the bar, menus, OSD and notifications draw empty (#376). shell-colors.py
# imports QtQuick below 6.12 in Omarchy's files and the user's clones of them
# (nothing on Qt 6.11); a pacman hook does it again after Omarchy or Qt
# updates. Before the plugins below: omacvm.monitor is built from Omarchy's panel.
if system; then
  install -Dm755 "$R/guest/shell-colors.py" /usr/local/lib/omacvm/shell-colors.py
  install -Dm644 /dev/stdin /etc/pacman.d/hooks/zz-omacvm-shell-colors.hook <<'HOOK'
[Trigger]
Type = Path
Operation = Install
Operation = Upgrade
Target = usr/share/omarchy/shell/*
Target = usr/lib/qt6/qml/QtQuick/plugins.qmltypes

[Action]
Description = OmacVM: Omarchy's shell colours on Qt 6.12 (#376)
When = PostTransaction
Exec = /usr/local/lib/omacvm/shell-colors.py
HOOK
  st=$(session_state)
  if [[ $st == locked || $st == busy ]]; then
    # Under the lock only Omarchy's own files (the shell does not watch
    # them): a write in the user's plugin folder would reload the lock
    # screen without its password field. Those clones get it right after the
    # unlock (guest/restart-shell.sh), and the shell restarts then.
    r=$(/usr/local/lib/omacvm/shell-colors.py /usr/share/omarchy/shell 2>&1) || r="not all fixed: $r"
    s=$(home_run /usr/local/lib/omacvm/shell-colors.py --status "$H/.config/omarchy/plugins" 2>/dev/null < /dev/null) || s=""
    case $s in
      ""|*"to patch 0, to restore 0") ;;
      *) log "Omarchy shell colours: the plugin clones right after the next unlock"; restart_shell_later ;;
    esac
  else
    r=$(/usr/local/lib/omacvm/shell-colors.py --user "$U" 2>&1) || r="not all fixed: $r"
  fi
  case $r in
    nothing*) ;;
    patched*|restored*) log "Omarchy shell colours: $r"; restart_shell_later ;;
    *) log "Omarchy shell colours: $r" ;;
  esac
fi
# omarchy-mac asks Omarchy's own repo for hyprtoolkit and hyprland-guiutils by
# name; since 2026-10-18 it has no ARM builds of them, and omarchy update stops
# with "target not found" (omacom/omarchy-mac#741). omarchy-targets.sh leaves
# out what the repo lacks (Arch Linux ARM's builds fill in); its pacman hook
# does it again after Omarchy updates.
if system; then
  r=$(bash "$R/guest/omarchy-targets.sh" --hook 2>&1) || r="failed: $r"
  case $r in patched:*|failed*) log "Omarchy's ARM package targets: $r" ;; esac
fi

if system; then
  log "system: SSH from the Mac, bootable snapshots, DNS fallback"
  # Omarchy's firewall denies everything inbound; the Mac may still reach SSH.
  ufw allow from "${HOST%.*}.0/24" to any port 22 proto tcp comment "omacvm: ssh from the Mac" >/dev/null 2>&1 || true
  # OmacVM.app's fast network (vmnet): the Mac reaches SSH from 192.168.77.1
  # (only the Mac: other VMs on that network do not). For every app VM, since
  # the app's own button can turn the fast network on without an apply.
  if [[ $TYPE == app ]]; then
    ufw allow from 192.168.77.1 to any port 22 proto tcp comment "omacvm: ssh from the Mac (fast network)" >/dev/null 2>&1 || true
  else
    ufw delete allow from 192.168.77.1 to any port 22 proto tcp >/dev/null 2>&1 || true
  fi
else
  # A repair, or a feature switch (apply.sh): the rest stays as it is.
  log "only: $(tr , ' ' <<<"${ONLY:1:-1}")"
fi
# Network cards without a link: their routes are skipped at once. OmacVM.app
# moves a running VM between its two cards (fast network <-> QEMU's user
# network) by their links; the kernel kept sending on the card whose link
# went down until NetworkManager dropped its route, about 6 s without
# internet at each move (seen on the Mac mini). App VMs only.
if [[ $TYPE == app ]]; then
  printf '%s\n' "# OmacVM.app: skip the routes of a network card without a link (src/guest/install.sh)" \
    "net.ipv4.conf.all.ignore_routes_with_linkdown = 1" "net.ipv6.conf.all.ignore_routes_with_linkdown = 1" \
    > /etc/sysctl.d/90-omacvm-net.conf
  sysctl -q -p /etc/sysctl.d/90-omacvm-net.conf >/dev/null 2>&1 || true
elif [[ -e /etc/sysctl.d/90-omacvm-net.conf ]]; then
  rm -f /etc/sysctl.d/90-omacvm-net.conf
  sysctl -q -w net.ipv4.conf.all.ignore_routes_with_linkdown=0 net.ipv6.conf.all.ignore_routes_with_linkdown=0 >/dev/null 2>&1 || true
fi
# A VM switched off during pacman keeps pacman's lock, and every pacman below
# would fail. Wait for one that runs (omarchy update); a lock without pacman goes.
for ((i = 0; i < 120; i++)); do
  [[ -e /var/lib/pacman/db.lck ]] && pgrep -x pacman >/dev/null || break
  (( i )) || log "waiting for pacman (another install runs)"
  sleep 5
done
if [[ -e /var/lib/pacman/db.lck ]]; then
  pgrep -x pacman >/dev/null && { echo "guest/install.sh: pacman still runs after 10 minutes: try again when it is done" >&2; exit 1; }
  log "pacman's lock from an install that was cut off: removed"
  rm -f /var/lib/pacman/db.lck
fi
# Packages: only ones the VM lacks, never an update of one it has
# (guest/pkg-add says why). And the graphics still open at the end.
"$R/guest/gbm-guard" begin && GBM_GUARD=1
"$R/guest/pkg-add" jq || { echo "guest/install.sh: pacman could not install jq (see above)" >&2; exit 1; }
if system && command -v grub-mkconfig >/dev/null; then
  # Snapshots (snapper, set up by omarchy-mac) appear in the GRUB menu.
  "$R/guest/pkg-add" grub-btrfs inotify-tools
  # Read-only snapshots picked in GRUB boot with a temporary writable overlay
  # (Omarchy does this with Limine on x86; omarchy-mac uses GRUB); Omarchy
  # 4.5's Limine hook out (the file says why).
  install -Dm644 "$R/guest/mkinitcpio-omacvm.conf" /etc/mkinitcpio.conf.d/zz-omacvm.conf
  systemctl enable --now grub-btrfsd >/dev/null 2>&1 || true
  # Arch Linux ARM's kernel under a name GRUB pairs with its initramfs.
  "$R/kernel/stock-kernel.sh"
fi
if system; then
  printf '[Resolve]\nFallbackDNS=1.1.1.1 9.9.9.9 2606:4700:4700::1111 2620:fe::fe\n' |
    install -Dm644 /dev/stdin /etc/systemd/resolved.conf.d/10-omacvm.conf
  systemctl try-restart systemd-resolved 2>/dev/null || true
fi
# ---- the Mac's proxy (src/tests/proxy.sh runs this block) ----
# The Mac's proxy from the build (#122) follows the network the VM is on
# (#232): base-install.sh left it in environment.d (for the install), a fixed
# 10.0.2.2:PORT that only QEMU's network has. From here /etc/omacvm/proxy.env
# keeps it and omacvm-proxy-env picks, at each login, what this network
# reaches (guest/proxy-env). Only OmacVM's own files (their first line) move.
PX_REC=/etc/omacvm/proxy.env PX_ENVD=/etc/environment.d/90-omacvm-proxy.conf PX_PROF=/etc/profile.d/omacvm-proxy.sh
PX_GEN=/etc/systemd/user-environment-generators/90-omacvm-proxy PX_BIN=/usr/local/bin/omacvm-proxy-env
PX_MINE="# The Mac's proxy when this VM was built (OmacVM"
px_mine() { [[ -f $1 ]] && [[ $(head -1 "$1") == "$PX_MINE"* ]]; }
if system; then
  if px_mine "$PX_ENVD"; then
    [[ -s $PX_REC ]] || install -Dm644 "$PX_ENVD" "$PX_REC"
    rm -f "$PX_ENVD"
  fi
  if [[ -s $PX_REC ]]; then
    log "the Mac's proxy from the build: for the network the VM is on, at each login"
    install -Dm755 "$R/guest/proxy-env" "$PX_BIN"
    install -Dm755 "$R/guest/proxy-generator" "$PX_GEN"
    [[ -e $PX_PROF ]] && ! px_mine "$PX_PROF" || install -Dm644 "$R/guest/proxy-profile.sh" "$PX_PROF"
  else
    rm -f "$PX_BIN" "$PX_GEN"
    ! px_mine "$PX_PROF" || rm -f "$PX_PROF"
  fi
fi
# ---- end of the Mac's proxy ----
if ! want autologin; then
  :
elif greetd_in_use; then
  # Omarchy 4.6's login (greetd): its own command writes the file; at the next boot.
  OSL=/usr/share/omarchy/bin/omarchy-system-login
  if [[ ${F[autologin]} == on && $(greetd_autologin_user) != "$U" ]]; then
    "$OSL" "$U" --autologin >/dev/null && log "autologin: greetd logs the desktop user in from the next start" \
      || log "autologin: omarchy-system-login --autologin failed"
  elif [[ ${F[autologin]} != on && -n $(greetd_autologin_user) ]]; then
    "$OSL" --no-autologin >/dev/null && log "autologin: off (greetd)" || log "autologin: omarchy-system-login --no-autologin failed"
  fi
  rm -f "$AUTOLOGIN_CONF"   # SDDM's file of OmacVM's from before 4.6: nobody reads it now
elif [[ ${F[autologin]} == on ]]; then
  # The Mac is FileVault-encrypted and locked already; hyprlock still locks
  # the session after idle (unless no-idle-lock is on).
  install -Dm644 /dev/stdin "$AUTOLOGIN_CONF" <<EOF
[Autologin]
User=$U
Session=hyprland-uwsm
Relogin=false
EOF
else
  rm -f "$AUTOLOGIN_CONF"
  # Off means off: another file that logs someone in (an Omarchy install, a
  # migration) is kept beside, as NAME.omacvm-off, which SDDM does not read.
  while IFS= read -r f; do
    [[ -n $f ]] || continue
    mv -f "$f" "$f.omacvm-off" && log "autologin: off ($f kept as $f.omacvm-off)"
  done < <(sddm_autologin_others)
  [[ -z $(sddm_autologin_user) ]] || log "autologin: SDDM still logs $(sddm_autologin_user) in (/etc/sddm.conf or /usr/lib/sddm/sddm.conf.d): remove [Autologin] there"
fi
# Omarchy's login screen logs in as SDDM's last user: one that names nobody
# (a new VM nobody logged in to yet) gets the desktop user (#837).
r=$(sddm_last_user_set "$U") || r="login screen: SDDM's last user could not be set ($SDDM_STATE)"
[[ -z $r ]] || log "$r"

# Omarchy's idle screensaver and lock: its own "Stay Awake" switch turns both
# off (the shell watches the file). The marker remembers that OmacVM set it, so
# turning the feature back on never undoes a Stay Awake the user chose.
STAY=$H/.local/state/omarchy/indicators/stay-awake
MARK=$H/.local/state/omacvm/stay-awake-by-omacvm
# The Mac's clock: --clock-format-b64 comes from clock/mac-clock.swift (apply.sh).
if ! want mac-clock; then
  :
elif [[ ${F[mac-clock]} == on ]]; then
  if [[ -n $CLOCK_FMT ]]; then log "clock"; "$R/clock/guest/clock.sh" "$U" on "$CLOCK_FMT"; fi
else
  "$R/clock/guest/clock.sh" "$U" off
fi

if ! want no-idle-lock; then
  :
elif [[ ${F[no-idle-lock]} == on ]]; then
  log "idle screensaver and lock: disabled (the Mac's lock protects the VM)"
  home_mkdir "$(dirname "$STAY")" "$(dirname "$MARK")"
  home_run touch "$STAY" "$MARK"
elif [[ -f $MARK ]]; then
  home_run rm -f "$STAY" "$MARK"
fi

# Sound, speakers and microphone, on every route: PipeWire's ALSA, PulseAudio
# and JACK parts (omarchy-mac installs them only on Apple hardware; the VM's
# card is Intel HDA).
# pipewire-jack replaces jack2.
if system && ! pacman -Q pipewire-alsa pipewire-pulse pipewire-jack rtkit >/dev/null 2>&1; then
  log "sound: PipeWire's ALSA, PulseAudio and JACK parts"
  pacman -Q jack2 >/dev/null 2>&1 && pacman -Rdd --noconfirm jack2 >/dev/null
  "$R/guest/pkg-add" pipewire-alsa pipewire-pulse pipewire-jack rtkit || true
  user_ctl restart pipewire pipewire-pulse wireplumber 2>/dev/null || true
fi
# PipeWire's sound threads get real-time priority through RTKit. RTKit's
# watchdog demotes them for good after the VM was stopped (sound/
# rtkit-no-canary.conf says why): run it without the watchdog. PipeWire
# asks again at its next start (the next login).
if system && ! cmp -s "$R/guest/sound/rtkit-no-canary.conf" /etc/systemd/system/rtkit-daemon.service.d/90-omacvm-no-canary.conf; then
  log "sound: PipeWire stays real-time after the VM was stopped"
  install -Dm644 "$R/guest/sound/rtkit-no-canary.conf" /etc/systemd/system/rtkit-daemon.service.d/90-omacvm-no-canary.conf
  systemctl daemon-reload || true
  systemctl try-restart rtkit-daemon.service 2>/dev/null || true
fi
if system; then
  log "OmacVM.app"; "$R/app/guest/install.sh" "$U"
fi
# Hyprland settings every route needs (omacvm_vm.lua, each says why): Hyprland
# 0.57's quirks:skip_non_kms_dmabuf_formats off, else virtio-gpu leaves apps no
# format with alpha and the shell's panels and notifications black out the
# screen (#630). Hyprland reads it at its start. And OmacVM's folder ahead of
# Omarchy's bin on the session's PATH (#748): Hyprland's reload of the file
# gives it to the keys at once, the shell gets it below.
hypr_vm=""
if system; then
  r=$("$R/guest/hypr-vm.sh" "$U" 2>&1) || r="failed: $r"
  hypr_vm=$r
  case $r in
    added|updated) log "Hyprland: OmacVM's settings for every VM $r (the Bridge's night light toggle ahead of Omarchy's now; on Hyprland 0.57: transparent panels and notifications from the next login)" ;;
    "") ;;
    *) log "Hyprland: OmacVM's settings for every VM: $r" ;;
  esac
fi
# Chromium's video through V4L2: OmacVM.app VMs only (off on the other routes
# above). Its own step, so the control centre can repair it alone.
if want chromium-video && [[ $TYPE == app ]]; then
  if [[ ${F[chromium-video]} == on ]]; then
    log "Chromium video on the Mac's media engine"
    "$R/vdec/guest/install.sh" "$U" on || not_set_up chromium-video "Chromium video"
  else
    "$R/vdec/guest/install.sh" "$U" off || not_set_up chromium-video "Chromium video (off)"
  fi
fi
# Prefer VP9 on YouTube (experimental): OmacVM's no-AV1 extension as an
# external extension of Google Chrome and Chromium. Off removes it on every
# apply; nothing of it runs or talks to the Mac.
if want youtube-vp9 && [[ $TYPE == app ]]; then
  if [[ ${F[youtube-vp9]} == on ]]; then
    log "Prefer VP9 on YouTube (experimental)"
    "$R/youtube-vp9/guest/install.sh" on || not_set_up youtube-vp9 "Prefer VP9 on YouTube"
  else
    "$R/youtube-vp9/guest/install.sh" off || not_set_up youtube-vp9 "Prefer VP9 on YouTube (off)"
  fi
fi
# Vulkan (Venus): OmacVM's Mesa for it, built once in the VM. Its own step,
# so the control centre can repair it alone.
if want vulkan && [[ $TYPE == app ]]; then
  if [[ ${F[vulkan]} == on ]]; then
    log "OmacVM's own Mesa for WebGPU and GPU compute (the first time it builds in the VM, a few minutes)"
    "$R/app/guest/venus/install.sh" --force || not_set_up vulkan "OmacVM's own Mesa (GL is as it was)"
  elif [[ -e /opt/omacvm-mesa ]]; then
    log "OmacVM's own Mesa: removed; Vulkan follows the Graphics setting"
    "$R/app/guest/venus/install.sh" --remove || not_set_up vulkan "OmacVM's own Mesa (off)"
  fi
  # The driver check after each boot follows the switch (a switch runs only this step).
  "$R/app/guest/venus/timer.sh" || true
fi
# WebGPU and GPU compute on the VM's Vulkan (OmacVM.app): OpenCL, the
# "Chromium (WebGPU)" entry and Firefox's switch while Graphics gives the VM
# Vulkan, else none of it (venus/compute.sh). After the vulkan step: its Mesa
# brings its own. Its own step, so the control centre can switch it alone.
if want gpu-compute && [[ $TYPE == app ]]; then
  "$R/app/guest/venus/compute.sh" "${F[gpu-compute]}" || not_set_up gpu-compute "WebGPU and GPU compute"
fi
# x86 apps: box64, built once in the VM as a pacman package. Every route.
if want x86-apps; then
  if [[ ${F[x86-apps]} == on ]]; then
    log "x86 apps (the first time: box64 builds in the VM, a few minutes)"
    "$R/x86/guest/install.sh" on || not_set_up x86-apps "x86 apps"
  else
    "$R/x86/guest/install.sh" off || not_set_up x86-apps "x86 apps (off)"
  fi
fi
# The Mac's input methods (OmacVM.app): OmacVM's Fcitx5 module, built once in
# the VM as a pacman package, and its port's rule. Off on the other routes.
if want mac-ime; then
  if [[ ${F[mac-ime]} == on ]]; then
    log "the Mac's input methods (experimental; the first time a small Fcitx5 module builds)"
    "$R/ime/guest/install.sh" "$U" on || not_set_up mac-ime "Mac input methods"
  else
    "$R/ime/guest/install.sh" "$U" off || not_set_up mac-ime "Mac input methods (off)"
  fi
fi
# Drag and drop of files from the Mac (OmacVM.app): the drop helper, built
# once in the VM, its service, the share's mount and the port's rule. Off on
# the other routes (nothing is installed there).
if want drag-drop; then
  if [[ ${F[drag-drop]} == on ]]; then
    log "drag and drop of files from the Mac (experimental; the first time a small helper builds)"
    "$R/drop/guest/install.sh" "$U" on || not_set_up drag-drop "drag and drop"
  else
    "$R/drop/guest/install.sh" "$U" off || not_set_up drag-drop "drag and drop (off)"
  fi
fi
# A USB security key on the Mac (OmacVM.app): the relay omacvm-fido, its
# system service and the port's rule, which starts it once the port is there.
if want security-key; then
  if [[ ${F[security-key]} == on ]]; then
    log "the USB security key (experimental)"
    "$R/fido/guest/install.sh" on || not_set_up security-key "USB security key"
  else
    "$R/fido/guest/install.sh" off || not_set_up security-key "USB security key (off)"
  fi
fi
# Mission Control (Omarchy 4.5): the Mac Mission Control plugin, OmacVM's
# pinned copy (missioncontrol/PIN). Off on every apply undoes only what
# OmacVM switched on; a copy of the owner's own is never written.
if want mission-control; then
  if [[ ${F[mission-control]} == on ]]; then
    log "Mission Control (the Mac Mission Control plugin)"
    "$R/missioncontrol/guest/install.sh" "$U" on || not_set_up mission-control "Mission Control"
    # A repair (omacvm apply --reinstall mission-control, --only here): windows it left hidden shown again,
    # a shell that hangs with the overview on screen restarted.
    [[ -z $ONLY ]] || "$R/missioncontrol/guest/install.sh" "$U" --repair || not_set_up mission-control "Mission Control (repair)"
  else
    "$R/missioncontrol/guest/install.sh" "$U" off || not_set_up mission-control "Mission Control (off)"
  fi
fi
# Fewer animations (experimental): OmacVM's own Hyprland file, borders change
# colour at once (animations/guest/install.sh). Off takes it away on every
# apply; Omarchy's own no-animations toggle is never touched.
if want fewer-animations; then
  if [[ ${F[fewer-animations]} == on ]]; then
    log "Fewer animations (experimental: borders change colour at once)"
    "$R/animations/guest/install.sh" "$U" on || not_set_up fewer-animations "Fewer animations"
  else
    "$R/animations/guest/install.sh" "$U" off || not_set_up fewer-animations "Fewer animations (off)"
  fi
fi
if ! want battery; then
  :
elif [[ ${F[battery]} == on ]]; then
  log "the Mac's battery"
  "$R/battery/guest/install.sh" on || not_set_up battery "the Mac's battery"
else
  # Says "battery: off" when there was something to take off.
  "$R/battery/guest/install.sh" off || not_set_up battery "the Mac's battery (off)"
fi
if system; then
  log "memory";     "$R/memory/guest/install.sh"
  log "disk";       "$R/disk/guest/install.sh"
  log "keyboard";   "$R/keyboard/guest/install.sh" "$U" "$layout" "${variant:-}"
fi
# Off means off on every route (off.sh): no service of the feature runs in the
# VM and nothing of it connects to the Mac.
if ! want gestures && ! want scroll-momentum; then
  :
elif [[ ${F[gestures]} == on ]]; then
  log "gestures";   "$R/gestures/guest/install.sh" "$U"
else
  gestures_off
fi
if ! want scroll-momentum; then
  :
elif [[ ${F[scroll-momentum]} == on ]]; then
  log "macOS-native scroll momentum (experimental)"; "$R/gestures/guest/glide.sh" "$U" on
elif [[ -f $H/.config/hypr/omacvm_glide.lua ]]; then
  log "scroll momentum: off"; "$R/gestures/guest/glide.sh" "$U" off
fi
if system; then log "workspaces"; "$R/workspaces/guest/install.sh" "$U"; fi
# Whether the Bridge's night light link was there before this run (the gate below).
nl_link_had=no; [[ -e $OMARCHY_OVERRIDES/omarchy-toggle-nightlight ]] && nl_link_had=yes
if ! want bridge; then
  :
elif [[ ${F[bridge]} == on ]]; then
  log "bridge";     "$R/bridge/guest/install.sh" "$U"
else
  bridge_off   # Omarchy's own Bluetooth, Wi-Fi and audio widgets come back
fi
# The menu's Nightlight runs in the Omarchy shell, with the PATH the shell
# started with (#748). A shell from before omacvm_vm.lua put OmacVM's folder
# first still finds Omarchy's toggle (hyprsunset): restarted once at the end
# (through Hyprland, so it gets Hyprland's new PATH), only when this run wrote
# omacvm_vm.lua or made the Bridge's link (the Bridge switched on after an
# update made with it off). A Hyprland that did not reload it keeps the old
# PATH: no restart on every apply then (omacvm check says to log out and in).
nl_link_made=no
[[ $nl_link_had == no && -e $OMARCHY_OVERRIDES/omarchy-toggle-nightlight ]] && nl_link_made=yes
if [[ ${F[bridge]} == on && ( $hypr_vm == added || $hypr_vm == updated || $nl_link_made == yes ) ]] && ! shell_runs_overrides; then
  log "bridge: the Omarchy shell restarts once, for the Mac's night light in its menu"
  restart_shell_later
fi
# External display brightness: Omarchy's own DDC/CI path (ddcutil) goes through
# the Bridge to the external Mac display an output is on. Only our ddcutil is
# ever removed; Omarchy's cached "no DDC here" (60 s) goes with each change.
DDC=/usr/local/bin/ddcutil
if ! want external-brightness; then
  :
elif [[ ${F[external-brightness]} == on ]]; then
  log "external display brightness"
  cmp -s "$R/bridge/guest/omacvm-ddcutil" "$DDC" || install -m755 "$R/bridge/guest/omacvm-ddcutil" "$DDC"
  rm -rf "/run/user/$(id -u "$U")/omarchy-brightness-display-ddc"
elif grep -qs '^# omacvm-ddcutil' "$DDC"; then
  log "external display brightness: off"
  rm -f "$DDC" && rm -rf "/run/user/$(id -u "$U")/omarchy-brightness-display-ddc"
fi
# The Apple logo's light: omacvm-logo, the VM's command for it (the Mac's Bridge plays it).
LOGO=/usr/local/bin/omacvm-logo
if ! want logo-light; then
  :
elif [[ ${F[logo-light]} == on ]]; then
  log "the Apple logo's light"
  cmp -s "$R/bridge/guest/omacvm-logo" "$LOGO" || install -m755 "$R/bridge/guest/omacvm-logo" "$LOGO"
elif [[ -e $LOGO ]]; then
  log "the Apple logo's light: off"
  rm -f "$LOGO"
fi
# Touch ID for sudo, polkit and 1Password (ADR 0041): the keys come from omacvm apply.
if want touch-id; then
  if [[ ${F[touch-id]} == on ]]; then
    log "Touch ID (sudo, polkit, 1Password)"; "$R/bridge/guest/touchid.sh" on "$U" || not_set_up touch-id "Touch ID"
  elif [[ -e /usr/lib/omacvm/omacvm-touchid || -e /etc/omacvm/touchid-key ]]; then
    log "Touch ID: off"; "$R/bridge/guest/touchid.sh" off "$U"
  elif [[ $TYPE == app && ! -e /etc/udev/rules.d/70-omacvm-auth.rules ]]; then
    # OmacVM.app gives every VM Touch ID's port (3.0.4): root's alone also while off.
    "$R/bridge/guest/touchid.sh" off "$U"
  fi
fi
# The control centre (omacvm in Omarchy): on, or gone again.
if want control-centre; then
  if [[ ${F[control-centre]} == on ]]; then log "control centre (omacvm)"
  elif [[ -e /usr/local/bin/omacvm || -f /etc/systemd/system/omacvm-check.socket ]]; then log "control centre: off"; fi
  if [[ ${F[control-centre]} == on || -e /usr/local/bin/omacvm || -f /etc/systemd/system/omacvm-check.socket ||
        -d $H/.config/omarchy/plugins/omacvm.control || -d $H/.local/state/omacvm/plugins-staged/omacvm.control ]]; then
    "$R/control/guest/install.sh" "$U" "${F[control-centre]}" "$TYPE" || not_set_up control-centre "control centre"
  fi
fi
# The Mac's camera: /dev/video42.
if want camera; then
  if [[ ${F[camera]} == on ]]; then log "camera (Mac Camera)"; fi
  "$R/camera/guest/install.sh" "$U" "$TYPE" "${F[camera]}" || not_set_up camera "camera"
fi
if ! want wallpaper; then
  :
elif [[ ${F[wallpaper]} == on ]]; then
  log "wallpaper";  "$R/wallpaper/guest/install.sh" "$U"
else
  wallpaper_off
fi
# Omanotch's VM side (omanotch/guest in this copy) builds and installs in the
# desktop session: omacvm-omanotch.service runs it at the next login, or right
# away when the session is running. A changed copy installs again.
# Earlier versions cloned Omanotch into the user's home; this copy is used now.
if want omanotch && [[ -d $H/.local/share/omanotch/.git ]]; then
  # git as the user: as root it refuses the user's repository (safe.directory),
  # prints nothing, and the copy would go with its changes.
  if st=$(home_run git -C "$H/.local/share/omanotch" status --porcelain 2>/dev/null < /dev/null) && [[ -z $st ]]; then
    home_run rm -rf "$H/.local/share/omanotch"
  else
    echo "  ~/.local/share/omanotch has local changes and is no longer used: left in place" >&2
  fi
fi
# OmacVM.app too: its full screen sits below the notch like the other routes'
# (its own notch-strip mode is an opt-in; Omanotch then leaves the strip alone).
if ! want omanotch; then
  :
elif [[ ${F[omanotch]} == on ]]; then
  # An empty notchcast is a broken install (seen once): build it again; a repair always does.
  [[ -e $H/.local/bin/notchcast && ! -s $H/.local/bin/notchcast ]] && home_run rm -f "$H/.local/bin/notchcast"
  [[ -n $ONLY ]] && home_run rm -f "$H/.local/state/omacvm/omanotch"
  # Python's compiled files are not Omanotch's: root's build.py (OmacVM.app's
  # display widget) leaves monitor/__pycache__ in each new copy, with new times.
  sum=$(cd "$R/omanotch/guest" && find . -type f ! -path '*/__pycache__/*' -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)
  stamp=$H/.local/state/omacvm/omanotch
  if [[ -x $H/.local/bin/notchcast && $(home_cat "$stamp") != "$sum" ]]; then
    log "Omanotch: changed, installs again"
    home_run rm -f "$H/.local/bin/notchcast"
  fi
  if [[ ! -x $H/.local/bin/notchcast ]]; then
    log "Omanotch (the bar beside the notch)"
    "$R/guest/pkg-add" base-devel lz4 wayland wayland-protocols git
    home_mkdir "$H/.local/state/omacvm"
    echo "$sum" | home_put "$stamp"
    install -m644 "$R/guest/omacvm-omanotch.service" /etc/systemd/user/
    systemctl --global enable omacvm-omanotch.service >/dev/null 2>&1
    if pgrep -u "$U" -x Hyprland >/dev/null; then
      user_ctl daemon-reload 2>/dev/null || true
      user_ctl start omacvm-omanotch.service 2>/dev/null || log "Omanotch: installs at the next login"
    else
      log "Omanotch: installs at the first login"
    fi
  fi
  # The Mac's address, so notchcast does not have to guess it.
  home_mkdir "$H/.config/systemd/user/notchcast.service.d"
  # OmacVM.app: its display sync already follows the window.
  # Also no start while notchcast is being built again: an older unit file
  # crash-looped into its start limit at the first login (3.0.6).
  { printf '[Unit]\nConditionFileIsExecutable=%%h/.local/bin/notchcast\nStartLimitIntervalSec=60\nStartLimitBurst=10\n'
    printf '[Service]\nEnvironment=NOTCHBAR_HOST=%s\n' "$HOST"
    if [[ $TYPE == app ]]; then printf 'Environment=NOTCHBAR_FOLLOW_MODE=0\n'; fi; } | home_put "$H/.config/systemd/user/notchcast.service.d/omacvm-host.conf"
  user_ctl daemon-reload 2>/dev/null || true
  # A notchcast stuck in its start limit (3.0.6) runs again, no reboot needed.
  user_ctl reset-failed notchcast.service 2>/dev/null || true
  if pgrep -u "$U" -x Hyprland >/dev/null && user_ctl -q is-enabled notchcast.service 2>/dev/null; then
    user_ctl restart notchcast.service 2>/dev/null || true
  fi
  # Notifications right under Omanotch's bar: the strip when parked, FullPanel's taller bar (see the script).
  install -Dm755 "$R/guest/omanotch-notifications.sh" /usr/local/lib/omacvm/omanotch-notifications.sh
  install -Dm644 /dev/stdin /etc/pacman.d/hooks/zz-omacvm-omanotch-notifications.hook <<'HOOK'
[Trigger]
Type = Path
Operation = Install
Operation = Upgrade
Target = usr/share/omarchy/shell/plugins/notifications/Service.qml

[Action]
Description = OmacVM: Omarchy's notifications under Omanotch's bar
When = PostTransaction
Exec = /usr/local/lib/omacvm/omanotch-notifications.sh on
HOOK
  if [[ -n $(/usr/local/lib/omacvm/omanotch-notifications.sh on || true) ]]; then restart_shell_later; fi
  # Omanotch's copies of Omarchy's bar and background follow Omarchy's
  # updates (its omanotch-copies.service, started from here after one).
  install -Dm755 "$R/guest/omanotch-copies-hook.sh" /usr/local/lib/omacvm/omanotch-copies-hook
  install -Dm644 /dev/stdin /etc/pacman.d/hooks/zz-omacvm-omanotch-copies.hook <<'HOOK'
[Trigger]
Type = Path
Operation = Install
Operation = Upgrade
Target = usr/share/omarchy/shell/plugins/bar/*
Target = usr/share/omarchy/shell/plugins/background/*

[Action]
Description = OmacVM: Omanotch's copies of Omarchy's bar and background follow it
When = PostTransaction
Exec = /usr/local/lib/omacvm/omanotch-copies-hook
HOOK
else
  # Also an Omanotch queued for the next login, not built yet.
  omanotch_off
fi
if ! want thp-kernel; then
  :
elif [[ ${F[thp-kernel]} == on ]]; then
  if command -v grub-mkconfig >/dev/null; then
    log "memory-optimized kernel"
    OMACVM_KERNEL_NEW=$KERNEL_NEW "$R/kernel/build-thp-kernel.sh" "$U" || not_set_up thp-kernel "memory-optimized kernel"
  else
    log "memory-optimized kernel skipped: this VM does not boot with GRUB"
  fi
elif [[ -f /boot/vmlinuz-linux ]] && command -v grub-mkconfig >/dev/null; then
  # Off: GRUB boots Arch Linux ARM's own kernel, by stock-kernel.sh's name
  # for it (with its initramfs).
  G=/etc/default/grub
  sed -i -e '/^GRUB_TOP_LEVEL="\/boot\/vmlinuz-linux-aarch64-thp"$/d' -e '/^GRUB_TOP_LEVEL="\/boot\/Image"$/d' $G
  grep -q '^GRUB_TOP_LEVEL=' $G || echo 'GRUB_TOP_LEVEL="/boot/vmlinuz-linux"' >> $G
fi
# The memory-optimized kernel's package goes once the VM no longer runs it
# (this run, or the next one after a reboot).
if want thp-kernel && [[ ${F[thp-kernel]} != on ]] && pacman -Q linux-aarch64-thp >/dev/null 2>&1; then
  if [[ $(uname -r) == *thp* ]]; then
    log "memory-optimized kernel: off, Arch Linux ARM's own kernel from the next boot"
  else
    log "memory-optimized kernel: off, removed"
    pacman -Rn --noconfirm $(pacman -Qq linux-aarch64-thp linux-aarch64-thp-headers 2>/dev/null) >/dev/null
  fi
fi
# Updated bar widgets only load in a new shell: guest/restart-shell.sh puts
# what this run staged in place and restarts the shell once if any it had
# loaded changed, never while the session is locked (then right after the
# unlock). No shell: the next one loads what is in place.
RS=$H/.local/state/omacvm/restart-shell
if pgrep -u "$U" -x quickshell >/dev/null 2>&1; then
  user_script "$R/guest/restart-shell.sh" || true
else
  home_run rm -f "$RS" < /dev/null
fi
# The initramfs and GRUB's menu: rebuilt only when what goes into them changed
# (several seconds on every apply and update otherwise). Kernel and hook
# updates rebuild the initramfs through pacman's own hook.
BOOT_STAMP=/var/lib/omacvm/boot-inputs
# A missing file or an empty folder's glob must not stop the install (pipefail).
digest() { { cat "$@" 2>/dev/null || true; } | sha256sum | cut -c1-16; }
init_conf=$(digest /etc/mkinitcpio.conf /etc/mkinitcpio.conf.d/* /etc/mkinitcpio.d/*)
init_in=$init_conf
for p in /etc/mkinitcpio.d/*.preset; do   # an image a preset builds is missing: rebuild
  [[ -f $p ]] || continue
  ( source "$p"; for n in "${PRESETS[@]}"; do i=${n}_image; [[ -z ${!i:-} || -f ${!i} ]] || exit 1; done ) ||
    init_in=missing
done
grub_old=$(sed -n 's/^grub //p' $BOOT_STAMP 2>/dev/null || true)
if [[ $(sed -n 's/^initramfs //p' $BOOT_STAMP 2>/dev/null || true) != "$init_in" ]]; then
  init_ok=; grub_old=
  if mkinitcpio -P >/dev/null 2>&1; then init_ok=$init_conf; fi
  sync   # /boot is FAT: an image the VM loses power over before it is written comes back broken
else
  init_ok=$init_in
fi
grub_digest() { echo "$(digest /etc/default/grub /etc/grub.d/*)-$(ls /boot | sha256sum | cut -c1-16)"; }   # + the kernels' names
grub_in=$(grub_digest)
[[ -f /boot/grub/grub.cfg ]] || grub_in=missing
grub_ok=$grub_in
# GRUB's menu written beside the old one, on the disk, then put in its place:
# grub-mkconfig rewrites grub.cfg in place, and a VM that lost power right
# after that found an empty menu (a GRUB prompt, 2026-11-06).
if [[ $grub_old != "$grub_in" ]] && command -v grub-mkconfig >/dev/null; then
  rm -f /boot/grub/grub.cfg.omacvm-new
  if grub-mkconfig -o /boot/grub/grub.cfg.omacvm-new >/dev/null 2>&1 && [[ -s /boot/grub/grub.cfg.omacvm-new ]] &&
     sync && mv -f /boot/grub/grub.cfg.omacvm-new /boot/grub/grub.cfg; then
    grub_ok=$(grub_digest)
  else
    rm -f /boot/grub/grub.cfg.omacvm-new; grub_ok=
  fi
fi
printf 'initramfs %s\ngrub %s\n' "$init_ok" "$grub_ok" | install -Dm644 /dev/stdin $BOOT_STAMP
for f in ${SOFT[@]+"${SOFT[@]}"}; do
  if [[ $STRICT == ",all," || $STRICT == *",$f,"* ]]; then
    echo "guest/install.sh: $f was not set up (see above)" >&2
    REPORTED=1; exit 1
  fi
done
# Omarchy 4.5 removes orphans on every update: OmacVM's packages and all
# they need now are installed on purpose (new VMs, prebuilt ones, a moved VM,
# every Update VM; a 4.0 VM gets it in the move).
om_v=$(pacman -Q omarchy 2>/dev/null | awk '{ print $2 }')
if [[ $om_v =~ ^([0-9]+)\.([0-9]+) ]] && (( BASH_REMATCH[1] > 4 || (BASH_REMATCH[1] == 4 && BASH_REMATCH[2] >= 5) )); then
  "$R/guest/keep-explicit" >/dev/null || echo "guest/install.sh: OmacVM's packages not all marked as installed on purpose" >&2
fi
sync   # everything above on the disk: the Mac may stop the VM right after (Update VM, the move to Omarchy 4.5)
log "OmacVM guest side installed for $U (reboot to apply everything)"
