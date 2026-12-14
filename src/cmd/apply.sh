#!/bin/bash
# omacvm apply: put OmacVM onto a running OmacVM.app VM, or bring it up to
# this version: the Mac side the VM's features need, then the VM side.
#   omacvm apply [--vm NAME | --ip IP] [--vm-type app] [--user NAME]
#                [--feature NAME=on|off]... [--FEATURE | --no-FEATURE]...
#                [--keyboard "LAYOUT [VARIANT]"] [--key PRIVATE_KEY] [--vm-key PRIVATE_KEY] [--no-mac]
#                [--reset-host-key] [--reinstall FEATURE]... [--transaction] [--yes]
#                [--allow-downgrade] [--kernel]
# Features: `omacvm features` lists them (src/features.tsv). Not given: what the
# VM has (new to OmacVM: the defaults; a VM from before the control centre is
# asked once whether it gets it, yes with --yes or without a terminal).
# --no-mac leaves the Mac side alone.
# --reinstall FEATURE: repairs that feature only (its Mac helper is built
# again, its VM part installed again); the features stay as they are. A VM
# with another OmacVM version than this Mac gets all of this one (with that
# feature installed again).
# --transaction (the control centre's jobs): the new OmacVM goes into the VM
# beside the old one; if the VM side fails, the old one and the VM's earlier
# features come back and the run ends with exit code 4. A part that would
# only be logged otherwise fails the run too when it belongs to the job: the
# features switched or repaired, or for an update the parts it changes (by
# /etc/omacvm/installed.json); other parts keep being only logged.
# VM: the one named Omarchy, else the only running one. A stopped VM is
# started only when named with --vm (else exit 3: it is not started). User: the VM's desktop user. Key: ~/.ssh/omacvm, and an OmacVM.app VM's own (--vm-key, else its folder's ssh-key). Keyboard: the
# Mac's current layout. The VM's SSH host key is remembered the first time;
# --reset-host-key forgets it (a rebuilt VM). A retired Parallels, UTM or
# VMware Fusion VM is not touched (exit 3, src/lib/retired.sh).
# Exit codes: 0 done, 1 failed, 2 usage, 3 needs a person (see the message),
# 4 failed and rolled back (--transaction).
# A VM with a newer OmacVM than this omacvm is not touched (exit 3, before
# anything changes on the Mac or in the VM): an older copy would replace the
# VM's. --allow-downgrade goes back to this version on purpose.
# The memory-optimized kernel (thp-kernel) follows Arch Linux ARM's kernel, but
# a newer release is a kernel build in the VM (10 minutes to over an hour), so
# it is asked first in a terminal; --kernel builds it without asking, --yes or
# no terminal keeps the VM's kernel (OMACVM_KERNEL_NEW=build|keep: OmacVM.app's
# Update VM asked already).
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
source "$R/src/lib/mac.sh"
source "$R/src/lib/vm.sh"
source "$R/src/lib/features.sh"
source "$R/src/lib/graphics.sh"
source "$R/src/lib/mac-setup.sh"
source "$R/src/lib/omarchy-move.sh"
# A stop with no reason of its own (set -e after a command that said
# nothing, such as ssh when the VM closes the connection) says so, with the
# exit code and the last step: #771's move stopped at step 4 without a word.
# Exits 1-4 are apply's own and come with their message.
GI_LOG=""
apply_exit() {
  local rc=$?
  [[ -z $GI_LOG ]] || rm -f "$GI_LOG"
  (( rc <= 4 )) || printf '\033[1;31merror:\033[0m apply stopped (exit %s) after "%s" without saying why\n' "$rc" "${OMA_LAST:-the start}" >&2
  return "$rc"
}
trap apply_exit EXIT
features_load
VM=""; IP=""; TYPE=""; U=""; KEY=~/.ssh/omacvm; VMKEY=""; KB=""; MAC=1; NAMED=1; TOKEN=1; TRANSACTION=0
YES=0; NEWKEY=0; REINSTALL=(); KERNEL=0
SETN=(); SETV=()
set_feature() {   # NAME on|off (an old name too: idle-lock=off is no-idle-lock=on)
  local n v
  [[ $2 == on || $2 == off ]] || { echo "omacvm apply: --feature $1=$2: on or off" >&2; exit 2; }
  read -r n v <<<"$(feature_alias "$1" "$2")"
  feature_index "$n" >/dev/null || { echo "omacvm apply: unknown feature '$1' (omacvm features lists them)" >&2; exit 2; }
  SETN+=("$n"); SETV+=("$v")
}
while (( $# )); do
  case $1 in
    --vm) VM=$2; shift 2 ;;
    --ip) IP=$2; shift 2 ;;
    --vm-type) TYPE=$2; shift 2 ;;
    --user) U=$2; shift 2 ;;
    --key) KEY=$2; shift 2 ;;
    --vm-key) VMKEY=$2; shift 2 ;;
    --keyboard) KB=$2; shift 2 ;;
    --no-mac) MAC=0; shift ;;
    --reset-host-key) export OMA_PIN_RESET=1; NEWKEY=1; shift ;;
    --transaction) TRANSACTION=1; shift ;;
    --yes|-y) YES=1; shift ;;
    --allow-downgrade) export OMACVM_ALLOW_DOWNGRADE=1; shift ;;
    --kernel) KERNEL=1; shift ;;
    --reinstall) f=$(feature_alias "${2:-}"); f=${f%% *}
                 feature_index "$f" >/dev/null || { echo "omacvm apply: --reinstall: unknown feature '${2:-}' (omacvm features lists them)" >&2; exit 2; }
                 REINSTALL+=("$f"); shift 2 ;;
    --no-token) TOKEN=0; shift ;;   # prebuilt images: no Bridge token in the VM
    --no-tools) shift ;;   # nothing to leave out any more (OmacVM.app's apply-vm.sh passes it for images)
    --feature) set_feature "${2%%=*}" "${2#*=}"; shift 2 ;;
    --no-*) set_feature "${1#--no-}" off; shift ;;
    -h|--help) sed -n '2,37s/^# \{0,1\}//p' "$0"; exit 0 ;;
    --*) f=$(feature_alias "${1#--}"); feature_index "${f%% *}" >/dev/null || { echo "omacvm apply: unknown option $1 (see --help)" >&2; exit 2; }
         set_feature "${1#--}" on; shift ;;
    *) echo "omacvm apply: unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done
# Steps for the control centre's progress (step, lib/mac.sh).
(( OMA_STEPS )) || OMA_STEPS=$(( MAC ? 4 : 3 ))
macos=$(sw_vers -productVersion 2>/dev/null)
(( ${macos%%.*} >= 15 )) || { echo "omacvm apply: OmacVM.app needs macOS 15 (Sequoia) or newer; this Mac runs $macos" >&2; exit 3; }
export OMA_KEY=$KEY
[[ -f $KEY ]] || { log "SSH key for the VM: $KEY"; mkdir -p "$(dirname "$KEY")" && chmod 700 "$(dirname "$KEY")"; ssh-keygen -t ed25519 -N "" -C omacvm -f "$KEY" -q; }
NOTCH=$(mac_tool mac-notch 2>/dev/null || echo none)

# ---------- which VM ----------
# An OmacVM.app VM in the middle of its move to Omarchy 4.5: not started, not
# changed (the app's Resume or Undo comes first).
if [[ -n $VM && ( -z $TYPE || $TYPE == app ) ]] && md=$(app_dir "$VM" 2>/dev/null) && move_open "$md"; then
  echo "omacvm apply: $(move_open_text "$VM"); nothing was changed" >&2
  exit 3
fi
# Its SSH host key: remembered now when there is none yet, checked after that.
export OMA_PIN_NEW=1
if [[ -n $IP ]]; then
  [[ -n $TYPE ]] || TYPE=$(vm_type "${VM:-Omarchy}") || TYPE=app
  route_retired "$TYPE" && retired_stop "${VM:-the VM at $IP}" "$TYPE"
  if [[ -n $VM ]]; then vm_pin "$VM" "$TYPE"
  else VM="the VM at $IP"; NAMED=0; OMA_PIN=""; OMA_PIN_ARGS="--ip $IP --vm-type $TYPE"; export OMA_PIN OMA_PIN_ARGS; fi   # an address is no identity (DHCP reuses it): no key kept
else
  resolve_vm start
fi
[[ $TYPE == app ]] || { echo "omacvm apply: --vm-type app (the only one)" >&2; exit 2; }
# OmacVM.app: the VM folder's own SSH key (app_ssh_key), made now when the
# folder has none; put into the VM below.
if [[ -n $VMKEY ]]; then OMA_VM_KEY=$VMKEY
elif [[ $TYPE == app ]] && (( NAMED )) && d=$(app_dir "$VM" 2>/dev/null); then OMA_VM_KEY=$(app_ssh_key "$d") || OMA_VM_KEY=""
fi
export OMA_VM_KEY
ssh_ok=0; (wait_ssh "$IP" 120) >/dev/null 2>&1 || ssh_ok=$?
(( ssh_ok != 3 )) || { hostkey_error; exit 3; }
if (( ssh_ok )); then
  if [[ $TYPE == app && -n ${OMA_VM_KEY:-} && -s ${OMA_VM_KEY:-}.pub ]]; then
    # OmacVM.app adds the folder's key through the guest agent as the VM starts.
    printf "\033[1;31merror:\033[0m %s doesn't let this Mac in over SSH (%s).\n" "$VM" "$IP" >&2
    printf "Start it once in OmacVM.app (the app adds this VM folder's key as it starts), or open a\nterminal in the VM and run this once, then run omacvm apply again:\n\n  %s\n\n" \
      "$(ssh_setup_command app "$OMA_VM_KEY.pub")" >&2
  else
    printf '\033[1;31merror:\033[0m no SSH access to %s (%s).\n' "$VM" "$IP" >&2
    printf 'If OmacVM did not build this VM, or built it on another Mac, open a terminal in it and run\nthis once (it lets OmacVM in with its own key, from the Mac only), then run omacvm apply again:\n\n  %s\n\n' "$(ssh_setup_command "$TYPE")" >&2
  fi
  exit 3
fi
# OmacVM.app's VMs keep the layout chosen at setup (vm.env KEYBOARD, as the
# app's own apply-vm.sh passes it): a switch from the control centre or the
# command must not change it to the Mac's. Other VMs follow the Mac, with
# the PC layout they always had (a new VM's setup picks the Mac variant).
if [[ -z $KB && $TYPE == app ]] && (( NAMED )) && d=$(app_dir "$VM" 2>/dev/null); then
  KB=$(app_env "$d" KEYBOARD)
fi
[[ -n $KB ]] || KB=$("$R/src/keyboard/mac-layout.sh" --pc)
# It goes into the VM's shell and Hyprland's config: an XKB name only.
[[ $KB =~ ^[a-z]{2,8}( [A-Za-z0-9_-]{1,32})?$ ]] || die "keyboard layout '$KB' is no XKB \"LAYOUT [VARIANT]\" (pass --keyboard, e.g. \"de mac\")"
probe=$(vm_probe "$IP")
[[ -n $U ]] || U=$(sed -n 's/^OMACVM_USER=//p' <<<"$probe")
[[ -n $U ]] || die "no desktop user in '$VM' (pass --user NAME)"
# It goes into commands for the VM's shell: a plain user name only.
[[ $U =~ ^[a-z_][a-z0-9_-]*$ ]] || die "the desktop user $U is no plain user name (pass --user NAME)"
had=$(sed -n 's/^OMACVM_VERSION=//p' <<<"$probe")
now=$(cat "$R/src/VERSION")
# Never an older OmacVM over a newer one by mistake (an old checkout's omacvm
# beside a newer OmacVM.app, #233): stop before the Mac side, the VM's copy,
# its record or its firewall change.
if omacvm_downgrade apply "$( (( NAMED )) && echo "'$VM'" || echo "$VM")" "$had" "$now"; then
  failed_part "" "'$VM' has a newer OmacVM than this omacvm ($now): nothing was changed" mac
  exit 3
fi
# An OmacVM.app VM whose move to Omarchy 4.5 began and whose package switch
# is not done (the probe: guest/omarchy-move.sh pending; also when the Mac's
# journal says it is over: a disk kept by an older app): only the move's own
# apply (OMACVM_MOVE_RUN=1) goes on; stop before anything changes.
if [[ $TYPE == app && -z ${OMACVM_MOVE_RUN:-} ]] && grep -qx 'OMACVM_MOVE_PENDING=1' <<<"$probe"; then
  failed_part "" "$(move_open_text "$VM"); nothing was changed" vm
  exit 3
fi

# ---------- the features it gets ----------
features_read_env "$probe"
PREV=("${FV[@]}")   # what the VM has now: --transaction goes back to it
# New to OmacVM (or a prebuilt VM before its first apply): the defaults,
# Omanotch with a notch.
FRESH=0 PREBUILT_FRESH=0
if [[ -z $had ]] || grep -q '^OMACVM_PREBUILT_FRESH=1' <<<"$probe"; then
  FRESH=1
  # Its system is updated first (step update, below).
  grep -q '^OMACVM_PREBUILT_FRESH=1' <<<"$probe" && { PREBUILT_FRESH=1; OMA_STEPS=$((OMA_STEPS + 1)); }
  for ((i = 0; i < ${#FN[@]}; i++)); do FV[$i]=$(feature_default "$i"); done
fi
# OmacVM.app: the VM's record (its features file) over the VM's copy.
rd=""
if [[ $TYPE == app ]] && (( NAMED )) && rd=$(app_dir "$VM"); then
  [[ -z $had ]] || features_read_record "$rd"
fi
# What was switched outside OmacVM keeps its real state: the fast network
# (the app's button writes the fast-network file) and autologin (SDDM, also an
# Omarchy install's own file). An apply without --feature for them keeps it.
features_real "$probe" "$rd"
if [[ -n $had ]]; then
  while IFS= read -r l; do [[ -z $l ]] || info "$l"; done < <(features_drift_lines "kept, the record follows")
  # What the VM has now is the real state: a rollback goes back to it, not
  # to the record's mistake (it would set an autologin file aside).
  for x in ${DRIFT[@]+"${DRIFT[@]}"}; do
    IFS=$'\t' read -r n v _ <<<"$x"; PREV[$(feature_index "$n")]=$v
  done
fi
# A VM from before the control centre: one question (yes without a terminal).
cc=$(feature_index control-centre)
if [[ -n $had ]] && ! grep -q '^OMACVM_FEATURE_control_centre=' <<<"$probe" && [[ " ${SETN[*]:-} " != *" control-centre "* ]]; then
  FV[$cc]=on
  if (( ! YES )) && { : < /dev/tty; } 2>/dev/null; then
    source "$R/src/lib/setup.sh"
    ask_yn "Add the OmacVM control centre to '$VM' (omacvm in Omarchy: features, updates, report a problem)?" y || FV[$cc]=off
  fi
fi
for ((k = 0; k < ${#SETN[@]}; k++)); do FV[$(feature_index "${SETN[$k]}")]=${SETV[$k]}; done
before=("${FV[@]}"); features_fix
for ((i = 0; i < ${#FN[@]}; i++)); do
  [[ ${before[$i]} != "${FV[$i]}" ]] && info "${FTITLE[$i]}: off (it needs ${FNEEDS[$i]})"
done
on() { [[ ${FV[$(feature_index "$1")]} == on ]]; }
for f in ${REINSTALL[@]+"${REINSTALL[@]}"}; do
  on "$f" || { echo "omacvm apply: --reinstall $f: it is off in '$VM' (omacvm enable $f)" >&2; exit 2; }
done
# The Mac helpers the features need (mac_helper_of in src/lib/mac-setup.sh:
# the control centre asks the Mac through the Bridge).
needs_bridge() { mac_helpers_needed; mac_needs "OmacVM Bridge"; }
log "$TYPE VM '$VM' at $IP, user $U${had:+, OmacVM $had}"
info "features: $(for ((i = 0; i < ${#FN[@]}; i++)); do printf '%s=%s ' "${FN[$i]}" "${FV[$i]}"; done)"

# ---------- a newer memory-optimized kernel: asked before the long part ----------
KERNEL_NEW=${OMACVM_KERNEL_NEW:-keep}
khave=$(sed -n 's/^OMACVM_THP_KERNEL=//p' <<<"$probe" | tail -1)
if [[ -z ${OMACVM_KERNEL_NEW:-} ]] && on thp-kernel && [[ -n $khave ]]; then
  source "$R/src/kernel/alarm.sh"
  if klatest=$(alarm_kernel_latest) && [[ $klatest != "$khave" ]]; then
    kcpus=$(sed -n 's/^OMACVM_NPROC=//p' <<<"$probe" | tail -1)
    read -r klo khi <<<"$(kernel_build_minutes "$kcpus")"
    if (( KERNEL )); then
      KERNEL_NEW=build
    elif (( ! YES )) && { : < /dev/tty; } 2>/dev/null; then
      source "$R/src/lib/setup.sh"
      ask_yn "Arch Linux ARM has a newer kernel ($klatest; '$VM' has $khave). Build the memory-optimized kernel now? About $klo-$khi minutes on its ${kcpus:-?} CPUs" n && KERNEL_NEW=build
    fi
    kcmd="omacvm update --kernel"; (( NAMED )) && kcmd+=" --vm \"$VM\""
    [[ $KERNEL_NEW == build ]] || info "the memory-optimized kernel stays at $khave (Arch Linux ARM has $klatest): $kcmd builds it, about $klo-$khi minutes"
  elif (( KERNEL )); then
    if [[ -n ${klatest:-} ]]; then info "the memory-optimized kernel $khave is Arch Linux ARM's current one: nothing to build"
    else KERNEL_NEW=build; fi   # GitHub not reachable from the Mac: the VM looks itself
  fi
elif (( KERNEL )) && ! on thp-kernel; then
  info "--kernel: the memory-optimized kernel is off in '$VM' (omacvm enable thp-kernel)"
fi

# ---------- the Mac side ----------
# helper_of FEATURE: the Mac helper it needs built (empty: none).
helper_of() { mac_helper_of "$1"; [[ -z $MAC_HELPER ]] || echo "$MAC_HELPER"; }
# repair_forces FEATURE: the Mac helper a repair of it builds again even when
# it is up to date (empty: none). The control centre's repair is about the
# VM side: its Bridge is built only when it is missing, stopped or out of
# date (src/mac/install.sh). Forced, it restarted the Bridge in the middle of
# the job that the control centre was asking it about (2026-10-08: "OmacVM
# Bridge does not answer" while the Bridge row said works).
repair_forces() {
  [[ $1 == control-centre ]] || helper_of "$1"
}
if (( MAC )); then
  step mac "the Mac side"
  # OmacVM.app's apply (apply-vm.sh, or the app's omacvm the Bridge runs):
  # the Bridge runs the app's own omacvm for the control centre (cli_file_app).
  [[ -n ${OMACVM_APP_CLI:-} ]] && cli_file_app "$OMACVM_APP_CLI"
  args=(--quiet)
  # A repair builds that feature's Mac helper again (the others stay as they are).
  for f in ${REINSTALL[@]+"${REINSTALL[@]}"}; do
    h=$(repair_forces "$f"); [[ -n $h ]] && args+=(--force-app "$h")
  done
  # What this run needs from the Mac: the helpers of the features it turns on
  # or repairs. A helper that failed to build with these sources before is
  # not built again for anything else (the control centre's jobs), so a
  # switch that does not need it never stops on it.
  NEED=()
  for ((i = 0; i < ${#FN[@]}; i++)); do
    [[ ${FV[$i]} == on && ( ${PREV[$i]} != on || -z $had || " ${REINSTALL[*]:-} " == *" ${FN[$i]} "* ) ]] || continue
    h=$(helper_of "${FN[$i]}"); [[ -n $h && " ${NEED[*]:-} " != *" $h "* ]] && NEED+=("$h")
  done
  if (( TRANSACTION )); then
    args+=(--skip-failed)
    for h in ${NEED[@]+"${NEED[@]}"}; do args+=(--retry-app "$h"); done
  fi
  mac_helpers_needed
  mac_needs "OmacVM Bridge" || args+=(--no-bridge)
  mac_needs "OmacVM Gestures" || args+=(--skip-gestures)
  # Omanotch from src/omanotch: the app's full screen sits below the camera
  # and Omanotch fills the strip.
  mac_needs Omanotch && args+=(--omanotch)
  MAC_FAILED=$(mktemp -t omacvm-mac)
  mrc=0; OMACVM_MAC_FAILED_FILE=$MAC_FAILED "$R/src/mac/install.sh" "${args[@]}" || mrc=$?
  if (( mrc == 5 )); then
    # Which helpers did not build: one this run needs stops it (the VM is not
    # changed); the others keep their last build, and the VM side goes on.
    stop=""; others=()
    while IFS= read -r h; do
      [[ -n $h ]] || continue
      if [[ " ${NEED[*]:-} " == *" $h "* ]]; then stop=${stop:-$h}; else others+=("$h"); fi
    done < "$MAC_FAILED"
    rm -f "$MAC_FAILED"
    if [[ -n $stop ]]; then
      failed_part "$(mac_helper_feature "$stop")" "$stop did not build on the Mac" mac
      die "$stop did not build on the Mac (see above); the VM was not changed. On the Mac, omacvm update tries it again"
    fi
    (( ${#others[@]} )) && info "not built on the Mac: $(printf '%s, ' "${others[@]}" | sed 's/, $//') (after a failed build the one installed before keeps running; omacvm update tries again). The VM side goes on."
  elif (( mrc )); then
    rm -f "$MAC_FAILED"
    failed_part "" "the Mac side did not install" mac
    die "the Mac side did not install (see above); the VM was not changed"
  fi
  rm -f "$MAC_FAILED"
  # OmacVM.app's fast network: a system service (macOS asks for the password
  # once). Installed (or updated) when this run turns the fast network on or
  # repairs it. Any other run (another feature, an update) leaves it as it is:
  # a service that needs an update after an app update never stops it, the VM
  # then starts on QEMU's own network until the person updates the service.
  if [[ $TYPE == app ]] && on fast-network; then
    fni=$(feature_index fast-network)
    if [[ ${PREV[$fni]} != on || " ${SETN[*]:-} " == *" fast-network "* || " ${REINSTALL[*]:-} " == *" fast-network "* ]]; then
      rc=0; "$R/src/net/mac/install.sh" || rc=$?
      if (( rc == 3 )); then
        # Nobody to ask for the password here (a job a VM asked for through
        # the Bridge never becomes root, or no terminal): the switch is set
        # for the VM's next start, and OmacVM.app asks on the Mac then.
        info "fast network: its service on this Mac needs an administrator's password to install or update: OmacVM asks for it on the Mac at the VM's next start (or Update… under Fast network in OmacVM, or omacvm enable fast-network in Terminal); until then the VM starts on QEMU's own network"
      elif (( rc )); then
        if (( rc == 4 )); then why="the password dialog was cancelled: the fast network was not changed, the VM keeps its network"
        else why="its service did not install: the fast network was not changed, the VM keeps its network"; fi
        failed_part fast-network "$why" mac
        echo "omacvm apply: $why" >&2
        exit "$rc"
      fi
    else
      case $("$R/src/net/mac/install.sh" --status 2>/dev/null | head -1) in
        ok) ;;
        stopped) info "fast network: its service stopped trying after vmnet failed too often; the VM starts on QEMU's own network until the Mac restarts or: omacvm enable fast-network --vm \"$VM\"" ;;
        old) info "fast network: its service on this Mac needs an update for this OmacVM.app (macOS asks for your password once): omacvm enable fast-network --vm \"$VM\", or Update… in OmacVM. Until then the VM starts on QEMU's own network" ;;
        *) info "fast network: its service is not installed (or not running) on this Mac (macOS asks for your password once): omacvm enable fast-network --vm \"$VM\", or Install… in OmacVM. Until then the VM starts on QEMU's own network" ;;
      esac
    fi
  fi
fi

# An Omanotch from before OmacVM.app does not serve its VMs.
if on omanotch; then
  rc=0; omanotch_serves_app || rc=$?
  (( rc != 1 )) || info "Omanotch on this Mac is too old for OmacVM.app's VMs (it does not serve 127.0.0.1): the strip beside the notch stays empty until it is updated (omacvm update)"
fi

# ---------- the VM side ----------
T=$BRIDGE_TOKEN
# A Bridge installed a moment ago writes its token when it first starts.
if (( MAC )) && needs_bridge; then for _ in $(seq 20); do [[ -f $T ]] && break; sleep 1; done; fi
# External display brightness and the Apple logo's light: switches in the
# Bridge's config, which it takes within seconds. One Bridge serves every VM:
# the last apply sets them.
if (( MAC )) && needs_bridge; then
  c="$(dirname "$T")/config.json"
  for k in external-brightness:external_brightness logo-light:logo_light; do
    want=$(on "${k%%:*}" && echo true || echo false)
    if [[ -f $c ]]; then
      [[ $(plutil -extract "${k#*:}" raw -o - "$c" 2>/dev/null) == "$want" ]] ||
        plutil -replace "${k#*:}" -bool "$want" "$c"
    elif [[ $want == false ]]; then
      mkdir -p "$(dirname "$c")" && echo "{\"${k#*:}\": false}" > "$c"   # the Bridge adds the rest
    fi
  done
fi
# The gestures daemon says it too (OmacVM.app's VMs show it on 127.0.0.1 even
# without the Bridge). The Bridge's features need it in the VM before the Mac
# side is there: OmacVM.app's first apply is --no-mac, and on a Mac that never
# had the Bridge (Gestures off at setup) there was no token yet: the build
# stopped at "Adding OmacVM to the VM". The Bridge installed later keeps it.
# The VM folder's own SSH key, for root and the user, beside this Mac's key
# (never into an image: --image has no token). The user's ~/.ssh is written
# as the user (guest/ssh-key.sh). The key goes in on stdin, its first line,
# which read takes as it is (no shell reads it); the script follows it.
# vm_again WHAT CMD [ARG...]: a step in the VM that may run twice (its input
# a file, or made again for each try), tried again while ssh itself fails
# (exit 255), for up to OMACVM_APPLY_SSH_SECONDS (move-vm.sh: 120; unset: one
# try). A VM that just started can let SSH in and then not for a moment
# (move-vm.sh's vtry does the same for its own calls): #771, the move's
# apply stopped there. Any other exit is CMD's own answer. CMD's stderr is
# shown; 0, or CMD's last exit in VM_RC, with ssh's reason in VM_WHY.
VM_RC=0; VM_WHY=""
vm_again() {
  local what=$1 end e; shift
  end=$(( $(date +%s) + ${OMACVM_APPLY_SSH_SECONDS:-0} ))
  e=$(mktemp -t omacvm-again) || die "$what: no temporary file on the Mac"
  while :; do
    VM_RC=0; "$@" 2> "$e" || VM_RC=$?
    (( VM_RC == 255 )) || break
    VM_WHY=$(ssh_failure_why "$IP" "$e")
    (( $(date +%s) < end )) || break
    info "SSH to the VM dropped during $what ($VM_WHY): trying again"
    sleep "${OMACVM_SSH_PAUSE:-5}"
  done
  cat "$e" >&2; rm -f "$e"
  (( VM_RC == 0 ))
}
vm_die() {   # WHAT: after vm_again, apply ends with the step and how it failed
  (( VM_RC != 255 )) || die "$1 did not get into the VM: $VM_WHY"
  die "$1 did not get into the VM (exit $VM_RC in the VM, see above)"
}
vm_ssh_key() {   # the key in on stdin, its first line (read takes it as it is); the script follows it
  { printf '%s\n' "$pubkey"; cat "$R/src/guest/ssh-key.sh"; } | gssh "$IP" "IFS= read -r k && exec bash -s -- '$U' \"\$k\""
}
if (( TOKEN )) && [[ -n ${OMA_VM_KEY:-} && -s ${OMA_VM_KEY:-}.pub ]]; then
  log "the VM folder's SSH key -> $IP"
  pubkey=$(head -1 "$OMA_VM_KEY.pub"); re='^ssh-ed25519 [[:print:]]+$'
  [[ $pubkey =~ $re ]] || die "$OMA_VM_KEY.pub: not one ssh-ed25519 key line"
  vm_again "the VM folder's SSH key" vm_ssh_key || vm_die "The VM folder's SSH key"
fi
# vm_user_file NAME FILE: FILE as the desktop user's
# ~/.config/omacvm-bridge/NAME in the VM (600, the folder 700), written as the
# user: root's install -d -o there followed a link the user put in its place
# (~/.config/omacvm-bridge -> /etc: /etc became the user's). The commands are
# fixed text; the content only goes through cat. Before OmacVM's own copy is
# in the VM: nothing of src/ can be used here.
vm_user_file() {
  gssh "$IP" "set -e; u='$U'; H=\$(getent passwd \"\$u\" | cut -d: -f6)
    [ -n \"\$H\" ] && [ -d \"\$H\" ] || { echo \"the user \$u has no home folder\" >&2; exit 1; }; cd /
    exec setpriv --reuid=\"\$u\" --regid=\"\$(id -g \"\$u\")\" --init-groups -- env HOME=\"\$H\" /bin/sh -c '
      umask 077; d=\$1/.config/omacvm-bridge; mkdir -p \"\$d\" && chmod 700 \"\$d\" || exit 1
      t=\$(mktemp \"\$d/.\$2.XXXXXX\") || exit 1
      cat > \"\$t\" && mv -f \"\$t\" \"\$d/\$2\" || { rm -f \"\$t\"; exit 1; }' sh \"\$H\" '$1'" < "$2"
}
if (( TOKEN )) && { on gestures || needs_bridge; }; then bridge_token_ensure; fi
if (( ! TOKEN )); then
  :
elif [[ -f $T ]]; then
  log "bridge token -> $IP"
  vm_again "the bridge token" vm_user_file token "$T" || vm_die "The bridge token"
  # OmacVM.app: the VM's folder says which Mac's token the VM has now, so a
  # folder copied to another Mac is known as such there (src/lib/mac-setup.sh).
  if [[ $TYPE == app ]] && (( NAMED )) && d=$(app_dir "$VM" 2>/dev/null); then
    mac_setup_write "$d" "$T" || info "the VM folder's mac-setup record was not written"
  fi
elif needs_bridge; then
  die "no bridge token yet: the Mac side did not install (run omacvm apply without --no-mac)"
fi
# The VM's own key for the control centre (vm_key_ensure in lib/mac.sh).
if (( TOKEN && NAMED )) && on control-centre; then
  vk=$(vm_key_ensure "$TYPE" "$VM" "$( (( NEWKEY )) && echo new)")
  vm_again "the control centre's key" vm_user_file vm-key "$vk" || vm_die "The control centre's key"
fi
# Touch ID (ADR 0041): its own key, root's alone in the VM (PAM asks as
# root). The VM asks through the app's port: no Bridge token in it. Off: the Mac's copy goes (the VM's goes in guest/install.sh).
# A rebuilt VM (--reset-host-key) starts without the old one's theme.
if (( NEWKEY && NAMED )); then
  rm -f "$OMA_BRIDGE_SUPPORT/touchid-theme/$(basename "$(vm_key_file "$TYPE" "$VM")").json"
fi
if (( TOKEN && NAMED )) && on touch-id; then
  tk=$(touchid_key_ensure "$TYPE" "$VM" "$( (( NEWKEY )) && echo new)")
  vm_touchid_key() { gssh "$IP" "set -e; install -d -m755 /etc/omacvm; install -m600 -o root -g root /dev/stdin /etc/omacvm/touchid-key; rm -f /etc/omacvm/touchid-token" < "$tk"; }
  vm_again "Touch ID's key" vm_touchid_key || vm_die "Touch ID's key"
else
  # The key. The theme the VM sent for the Touch ID panel stays (colours
  # only): with Touch ID back on, the panel looks like the VM at once.
  if (( NAMED )); then
    rm -f "$(vm_key_file "$TYPE" "$VM").touchid"
  fi
  # On without a key: the VM's PAM line gets 403 and the password comes.
  if on touch-id; then log "Touch ID: not set up (it needs the VM by name and the Bridge token: not --ip, not --no-token)"; fi
fi
step copy "OmacVM into the VM"
log "OmacVM -> $IP:/usr/local/share/omacvm"
# Unpacked beside the one there; swapped in only once it is all there. The
# old one stays as omacvm.old until the VM side is done (--transaction goes
# back to it).
S=/usr/local/share/omacvm
# Each part in the VM ends with its own code, so a failed copy says which part
# it was; the VM's tar errors are shown then, quiet as before when it works (#771).
# It may run twice (vm_again): a copy cut between its two moves (the one
# there moved to omacvm.old, the new one not in yet) is put back first.
# cps: the Mac's tar and the VM side's exits.
cps=(0 0)
vm_copy() {
  cps=(0 0)
  COPYFILE_DISABLE=1 tar --no-xattrs -C "$R/src" --exclude build --exclude __pycache__ -czf - . |
    gssh "$IP" "if [ ! -d $S ] && [ -d $S.old ]; then mv $S.old $S || exit 13; fi
                rm -rf $S.new $S.old && mkdir -p $S.new || exit 11
                e=\$(mktemp) || exit 11
                if ! tar --no-same-owner -C $S.new -xzf - 2> \"\$e\"; then
                  sed 's/^/in the VM: /' \"\$e\" >&2; rm -f \"\$e\"; exit 12
                fi
                rm -f \"\$e\"
                if [ -d $S ]; then mv $S $S.old || exit 13; fi; mv $S.new $S || exit 13" ||
    cps=("${PIPESTATUS[@]}")
  # 255 only when the VM side ended that way and the Mac's tar did not fail first
  # (141: it lost its reader): tried again then.
  [[ ${cps[1]} == 255 && ( ${cps[0]} == 0 || ${cps[0]} == 141 ) ]] && return 255
  [[ ${cps[0]} == 0 && ${cps[1]} == 0 ]]
}
vm_again "copying OmacVM" vm_copy || true
if [[ ${cps[0]} != 0 || ${cps[1]} != 0 ]]; then
  # 141: the Mac's tar lost its reader (the VM side ended first).
  case ${cps[1]} in
    255) die "OmacVM did not get into the VM (SSH to the VM failed: ${VM_WHY:-no answer}): nothing changed there" ;;
    11) part="clearing the last copy in the VM" ;;
    12) [[ ${cps[0]} == 0 || ${cps[0]} == 141 ]] && part="unpacking it in the VM" || part="packing it on the Mac (tar exit ${cps[0]})" ;;
    13) die "OmacVM did not get into the VM (swapping the new copy in failed, see above): the one before is in $S or $S.old" ;;
    0) part="packing it on the Mac (tar exit ${cps[0]})" ;;
    *) part="the VM's copy step (exit ${cps[1]})" ;;
  esac
  die "OmacVM did not get into the VM ($part failed, see above): nothing changed there"
fi
# A disk the person kept in OmacVM.app after its move stopped (Keep This
# Disk): the VM learns it, so its move is over there too (check, status).
if [[ $TYPE == app ]] && (( NAMED )) && d=$(app_dir "$VM" 2>/dev/null) && move_kept "$d"; then
  gssh "$IP" "/usr/local/share/omacvm/guest/omarchy-move.sh keep" < /dev/null > /dev/null 2>&1 || info "the VM did not take the kept move (omarchy-move.sh keep)"
fi
# A VM fresh from a prebuilt image: its whole system up to date, once, before
# any feature installs a package (prebuilt/guest/first-update says why), and
# restarted when that brought a new kernel. Not updated: the apply goes on,
# and a feature whose packages the mirrors no longer have says so.
vm_restart() {   # the VM restarted and back on SSH (a new boot id) within 10 minutes
  local b now n
  b=$(gssh "$IP" "cat /proc/sys/kernel/random/boot_id" < /dev/null) || return 1
  gssh "$IP" "systemctl reboot" < /dev/null > /dev/null 2>&1 || true
  for ((n = 0; n < 120; n++)); do
    sleep 5
    now=$(gssh "$IP" "cat /proc/sys/kernel/random/boot_id" < /dev/null 2> /dev/null) || continue
    [[ -n $now && $now != "$b" ]] && return 0
  done
  return 1
}
if (( PREBUILT_FRESH )); then
  step update "the VM's system up to date (once, for a VM from a prebuilt image)"
  log "the VM's system up to date with omarchy update (once, for a VM from a prebuilt image)"
  ulog=$(mktemp -t omacvm-update)
  urc=0
  gssh "$IP" "$S/prebuilt/guest/first-update" < /dev/null 2>&1 | tee "$ulog" |
    while IFS= read -r l; do [[ -z $l ]] || log "${l#OmacVM: }"; done || urc=$?
  restart=$(grep -c '^OmacVM: restart: ' "$ulog") || restart=0
  why=$(grep '^OmacVM: ' "$ulog" | tail -1) || why=""
  rm -f "$ulog"
  # Updated, but the desktop's graphics would not start: a restart (the
  # setup's last step) would end at a black screen.
  if (( urc == 2 )); then
    failed_part "" "${why#OmacVM: }"
    die "the VM's system update left its graphics unable to start: do not restart the VM (see above)"
  fi
  # The connection dropped: the update goes on in its own unit (up to 40 minutes).
  if (( urc == 255 )); then
    log "the connection to the VM dropped: waiting for its update to end"
    for ((n = 0; n < 250; n++)); do
      gssh "$IP" "case \$(systemctl show -p ActiveState --value omacvm-system-update 2>/dev/null) in inactive|failed) exit 1 ;; esac" < /dev/null 2> /dev/null || break
      sleep 10
    done
  fi
  (( urc == 0 )) || info "the VM's system was not updated (see above): a feature whose packages the mirrors no longer have says so"
  if (( restart )); then
    log "restarting the VM into its new kernel"
    vm_restart || die "the VM did not come back after its restart: start it, then omacvm apply --vm \"$VM\" again"
  fi
fi
# guest_install VALUE...: guest/install.sh with these features (one on|off per
# FN), and GI_ARGS. KNOWN: the feature names the VM's copy knows (a copy of an
# older OmacVM, when going back), all when empty.
GI_ARGS=""; KNOWN=""
[[ $KERNEL_NEW == build ]] && GI_ARGS+=" --kernel-new build"
guest_install() {
  local fargs="" i fmt v=("$@")
  for ((i = 0; i < ${#FN[@]}; i++)); do
    if [[ -n $KNOWN && $'\n'$KNOWN$'\n' != *$'\n'${FN[$i]}$'\n'* ]]; then
      # A copy from before 3.0.1 knows no-idle-lock by its old name.
      [[ ${FN[$i]} == no-idle-lock && $'\n'$KNOWN$'\n' == *$'\n'idle-lock$'\n'* ]] &&
        fargs+=" --feature idle-lock=$(feature_flip "${v[$i]}")"
      continue
    fi
    fargs+=" --feature ${FN[$i]}=${v[$i]}"
  done
  # The Mac's clock format (the app's built copy, else swift; without either
  # the bar keeps its own format).
  if [[ ${v[$(feature_index mac-clock)]} == on ]] && fmt=$(mac_tool mac-clock 2>/dev/null) && [[ -n $fmt ]]; then
    fargs+=" --clock-format-b64 $(printf '%s\n' "$fmt" | base64)"
  fi
  # Its name, so the Mac's gestures helper tells it from another VM in the same app.
  (( NAMED )) && fargs+=" --vm-name-b64 $(printf %s "$VM" | base64 | tr -d '\n')"
  # The move to Omarchy 4.5's own apply (OmacVM.app's move-vm.sh): install.sh
  # waits for the move's switch (exit 0); for any other apply a switch not
  # done is a failure (exit 5, guest/omarchy-move.sh pending).
  local mv=""; [[ ${OMACVM_MOVE_RUN:-} == 1 ]] && mv="OMACVM_MOVE_RUN=1 "
  gssh "$IP" "$mv/usr/local/share/omacvm/guest/install.sh --user '$U' --keyboard '$KB' --vm-type $TYPE$fargs$GI_ARGS" < /dev/null
}
step vm "the VM side"
# OmacVM.app: what the VM's Graphics setting gives it on this Mac; with
# Vulkan the VM builds its Venus driver now (a copy of an older OmacVM,
# when going back, does not know the option).
GRAPHICS=""
if [[ $TYPE == app ]] && (( NAMED )) && gd=$(app_dir "$VM" 2>/dev/null); then
  GRAPHICS=$(graphics_wants "$gd")
  GI_ARGS+=" --graphics $GRAPHICS"
fi
# A repair installs only those features' parts again (all of OmacVM when the
# VM has another version: its other parts would not match the new copy).
ONLY=""
if (( ${#REINSTALL[@]} )); then
  if [[ -n $had && $had != "$now" ]]; then
    info "'$VM' has OmacVM $had: all of OmacVM $now goes in, $(IFS=,; echo "${REINSTALL[*]}") installed again"
  else
    ONLY=$(IFS=,; echo "${REINSTALL[*]}"); GI_ARGS+=" --only $ONLY"
  fi
# A feature switch (--feature that changes what the VM has) on a VM with
# this OmacVM: only the parts of the features that change (and parts this
# copy changed), not the whole VM side, which reloads Hyprland and its
# displays (lib/features.sh, feature_switch_parts). The same features again
# (apply-vm.sh passes them all) is a whole apply, as before; so is a switch
# while the VM's Graphics changed (the app step builds its Vulkan driver).
elif (( ${#SETN[@]} )) && [[ -n $had && $had == "$now" ]] && ! grep -q '^OMACVM_PREBUILT_FRESH=1' <<<"$probe" &&
     [[ $(sed -n 's/^OMACVM_GRAPHICS=//p' <<<"$probe" | tail -1) == "$GRAPHICS" ]]; then
  sw=""; switched=0
  for ((i = 0; i < ${#FN[@]}; i++)); do
    [[ ${FV[$i]} != "${PREV[$i]}" ]] || continue
    sw+=" ${FN[$i]}"
    [[ " ${SETN[*]} " == *" ${FN[$i]} "* ]] && switched=1
  done
  if (( switched )); then
    inst=$(gssh "$IP" "cat /etc/omacvm/installed.json 2>/dev/null" < /dev/null) || inst=""
    if ONLY=$(feature_switch_parts "$inst" "$("$R/src/release/manifest.py" digests --src "$R/src")" "$sw" "${FN[*]}"); then
      GI_ARGS+=" --only $ONLY"
    else
      ONLY=""
    fi
  fi
fi
# changed_features: the features whose part the VM has another digest of (its
# /etc/omacvm/installed.json); none when it does not say.
changed_features() {
  local inst
  inst=$(gssh "$IP" "cat /etc/omacvm/installed.json 2>/dev/null" < /dev/null) || inst=""
  [[ -n $inst ]] || return 0
  "$R/src/release/manifest.py" digests --src "$R/src" | python3 -c '
import json, sys
new = json.load(sys.stdin)["parts"]
try:
    old = json.loads(sys.argv[1]).get("parts") or {}
except ValueError:
    sys.exit(0)
feats = set(sys.argv[2].split())
print(",".join(sorted(k for k, v in new.items() if k in feats and (old.get(k) or {}).get("digest") != v["digest"])))
' "$inst" "${FN[*]}"
}
# A job fails also when a part that belongs to it was only logged as not set
# up: what it switches or repairs; for an update, the parts it changes. Parts
# that only failed quietly before keep doing so (an update never gets stuck
# on a part it does not touch).
if (( TRANSACTION )); then
  if (( ${#REINSTALL[@]} )); then strict=$(IFS=,; echo "${REINSTALL[*]}")
  elif (( ${#SETN[@]} )); then strict=$(IFS=,; echo "${SETN[*]}")
  else strict=$(changed_features) || strict=""; fi
  [[ -z $strict ]] || GI_ARGS+=" --strict $strict"
fi
# What the guest said, to name what failed.
GI_LOG=$(mktemp -t omacvm-apply)   # removed by apply_exit
# Why a part was not set up, from the guest's own lines. pkg-add's "update
# the system first" (its exit 3: an old package list, or a partial update it
# refused) is named whichever part said it: it holds for the whole VM, and
# the one way on is omarchy update (the control centre keys on "(omarchy
# update first)"). Else, when only the switched or repaired parts ran, the
# last "OmacVM: ..." line (an update runs every part: it could be another's).
why_not() {
  local log l
  log=$(sed "s/"$'\033'"\[[0-9;]*m//g" "$GI_LOG" | tr -d '\r')
  l=$(grep -E '^OmacVM: .* not installed: .*Update the system with omarchy update, then omacvm apply$' <<<"$log" | tail -1) || l=""
  if [[ $l == *"older than the mirrors"* ]]; then
    echo "Omarchy's package list is older than the mirrors (omarchy update first)"
  elif [[ -n $l ]]; then
    echo "its packages need newer versions of what the VM has (omarchy update first)"
  elif [[ -n $ONLY ]]; then
    l=$(grep -E '^OmacVM: ' <<<"$log" | tail -1) || l=""
    echo "${l#OmacVM: }"
  fi
}
what_failed() {
  local l part="" why
  l=$(sed "s/"$'\033'"\[[0-9;]*m//g" "$GI_LOG" | grep -E '^guest/install\.sh: ' | tail -1) || l=""
  if [[ $l =~ ^guest/install\.sh:\ ([a-z][a-z0-9-]*)\ was\ not\ set\ up ]] && feature_index "${BASH_REMATCH[1]}" >/dev/null; then
    part=${BASH_REMATCH[1]}
    why=$(why_not)
    failed_part "$part" "${FTITLE[$(feature_index "$part")]} was not set up${why:+: $why}"
  elif [[ $l =~ ^guest/install\.sh:\ failed\ during:\ (.*)$ ]]; then
    part=${BASH_REMATCH[1]}
    why=$(ONLY="" why_not)
    failed_part "" "the VM side stopped at: $part${why:+: $why}"
  else
    l=$(sed "s/"$'\033'"\[[0-9;]*m//g" "$GI_LOG" | grep -v '^[[:space:]]*$' | tail -1) || l=""
    failed_part "" "${l:-the VM side failed}"
  fi
}
if ! guest_install "${FV[@]}" 2>&1 | tee "$GI_LOG"; then
  what_failed
  if (( TRANSACTION )) && [[ -n $had ]] && gssh "$IP" "test -d $S.old" < /dev/null; then
    step rollback "back to what '$VM' had"
    log "the VM side failed: back to the OmacVM and the features '$VM' had"
    gssh "$IP" "set -e; rm -rf $S.failed; mv $S $S.failed; mv $S.old $S; rm -rf $S.failed" < /dev/null ||
      die "the VM side failed, and going back failed too: run omacvm apply --vm \"$VM\" again"
    KNOWN=$(gssh "$IP" "grep -v '^#' $S/features.tsv | cut -f1" < /dev/null) || KNOWN=""
    # A repair of the same version changed only those parts: only they go back.
    GI_ARGS=""; [[ -n $ONLY ]] && GI_ARGS=" --only $ONLY"
    guest_install "${PREV[@]}" || die "the VM side failed, and going back failed too: run omacvm apply --vm \"$VM\" again"
    if [[ $had != "$now" ]]; then
      echo "omacvm apply: rolled back: ${OMA_FAILED:+$OMA_FAILED; }'$VM' has OmacVM $had and its features again; this Mac keeps OmacVM $now. To go on: turn off or repair what failed, or omacvm apply --vm \"$VM\" again" >&2
    else
      echo "omacvm apply: rolled back: ${OMA_FAILED:+$OMA_FAILED; }'$VM' has its features from before again" >&2
    fi
    exit 4
  fi
  gssh "$IP" "rm -rf $S.old" < /dev/null || true
  die "the VM side failed${OMA_FAILED:+: $OMA_FAILED}"
fi
gssh "$IP" "rm -rf $S.old" < /dev/null || true
# What the VM frees goes back to the Mac: fewer update snapshots (once), the
# cleaner, a trim (guest/disk-space.sh, up to about a minute). Only after
# the VM side worked, as update snapshots are the way back to a system that
# worked, and not for a repair (--only).
if [[ -z $ONLY ]]; then
  r=$(gssh "$IP" "bash $S/guest/disk-space.sh" < /dev/null 2>&1) || true
  [[ -z $r ]] || info "disk space: $r"
fi
step finish "finishing"
# What it has now, per part (src/release/parts.tsv): the control centre
# compares it with an update's manifest.
# A part the last verified manifest has unchanged keeps its own release.
"$R/src/release/manifest.py" digests --src "$R/src" --manifest "$OMA_SUPPORT/updates.json" 2>/dev/null |
  gssh "$IP" "install -Dm644 /dev/stdin /etc/omacvm/installed.json" || info "installed.json not written (the update list may show every part)"
# OmacVM.app: this VM now draws Omarchy's own pointer. The app hides the Mac's
# over the window only for a VM with this file; VMs set up by older versions
# hid Omarchy's pointer and need the Mac's until they get this apply.
if [[ $TYPE == app ]] && (( NAMED )) && d=$(app_dir "$VM"); then
  echo omarchy > "$d/guest-pointer"
  # Which OmacVM the VM has now: the app offers "Update VM" while it has
  # an older one (or none recorded: made by an app before 3.0.1).
  echo "$now" > "$d/omacvm-version"
  # Which Omarchy it has (the app's Move to Omarchy 4.5 card): the guest's own
  # answer, once its OmacVM has omarchy-move.sh.
  if rec=$(gssh "$IP" "/usr/local/share/omacvm/guest/omarchy-move.sh record" < /dev/null 2>/dev/null) && rec=$(move_record "$rec"); then
    echo "$rec" > "$d/omarchy"
  fi
  # The app reads them at each start of the VM: a feature that is off gets
  # no port to the Mac's helpers and nothing on its virtio port (MacLinks.swift).
  # Vulkan without OmacVM's Mesa in the VM is off, in the record too: else it
  # says on, and `omacvm enable vulkan` finds nothing to change. Without it
  # the distro's venus (Mesa 26.2.3) gets the device, and every Vulkan app
  # fails with ERROR_OUT_OF_HOST_MEMORY.
  # (Only when the VM says it is missing: a failed SSH call changes nothing.)
  vk=0; on vulkan && { gssh "$IP" "test -f /etc/vulkan/icd.d/omacvm_venus_icd.json" < /dev/null 2>/dev/null || vk=$?; }
  if (( vk == 1 )); then
    info "Vulkan: not turned on, OmacVM's Mesa did not build in the VM (see above; the VM keeps OpenGL)"
    FV[$(feature_index vulkan)]=off
    gssh "$IP" "f=/etc/omacvm/env; [ ! -f \$f ] || sed -i 's/^OMACVM_FEATURE_vulkan=.*/OMACVM_FEATURE_vulkan=off/' \$f" < /dev/null 2>/dev/null || true
  fi
  feats=$(for ((i = 0; i < ${#FN[@]}; i++)); do printf '%s=%s ' "${FN[$i]}" "${FV[$i]}"; done)
  # The app reads them only when the VM starts: say which ones wait for that.
  app_features_write "$d" "${feats% }" || true   # 1 = unchanged (set -e)
  if app_running_dir "$d"; then
    l=$(app_links_stale "$d" "${feats% }" on)
    [[ -z $l ]] || info "OmacVM.app: $l only from the VM's next start: shut it down and start it again"
    l=$(app_links_stale "$d" "${feats% }" off)
    [[ -z $l ]] || info "OmacVM.app: $l off in the VM now; the Mac stops serving it at the VM's next start"
  fi
  # The fast network from the VM's next start: its own MAC address (the VMs
  # share vmnet's network), kept in fast-network, which the app reads. A VM
  # that runs keeps its network until then (app_fast_network_wish).
  if on fast-network; then
    l=$(app_fast_network_wish "$d" on) && info "$l"
  elif l=$(app_fast_network_wish "$d" off); then
    info "$l"
    # The root service only while one of this user's app VMs has the fast
    # network or runs on it (it would take the network from under a VM
    # that runs on it, which keeps it until it shuts down).
    if (( MAC )) && ! app_any_fast_network; then
      if app_any_on_vmnet; then
        info "the fast network's service stays installed while a VM runs on it (omacvm uninstall, or src/net/mac/install.sh --remove, takes it off)"
      elif ! "$R/src/net/mac/install.sh" --remove; then
        info "the fast network's service stays installed (omacvm uninstall, or src/net/mac/install.sh --remove, takes it off)"
      fi
    fi
  fi
  # Vulkan (Venus) from the VM's next start: the app reads the vulkan file
  # (on only with OmacVM's Mesa in the VM, see above).
  if on vulkan; then
    [[ -e $d/vulkan ]] || { : > "$d/vulkan"; [[ -z $(app_pid_dir "$d" 2>/dev/null) ]] ||
      info "OmacVM's own Mesa (vulkan feature): from the VM's next start (shut it down, then start it again)"; }
  elif [[ -e $d/vulkan ]]; then
    rm -f "$d/vulkan"
    [[ -z $(app_pid_dir "$d" 2>/dev/null) ]] ||
      info "OmacVM's own Mesa (vulkan feature): off from the VM's next start; Vulkan follows Graphics (next start: $(graphics_summary "$d"))"
  fi
  # Graphics: Automatic gives Vulkan only to a VM whose Venus driver sizes
  # GPU memory to the Mac's 16 KiB pages (the app reads venus-ready).
  if gssh "$IP" "/usr/local/share/omacvm/app/guest/venus/vulkan-virtio.sh --ready" < /dev/null 2>/dev/null; then
    : > "$d/venus-ready"
  else
    rm -f "$d/venus-ready"
    # Only a whole VM side builds it (src/app/guest/install.sh); a repair of
    # other features or a feature switch (--only) does not try, so it did not fail either.
    if [[ $GRAPHICS == vulkan ]] && ! graphics_forced "$d"; then
      if [[ -z $ONLY ]]; then
        info "Graphics: the VM's Vulkan driver did not build (see above): the VM runs on OpenGL until it is built (OmacVM in the VM: r on Graphics, or omacvm graphics --vm \"$VM\" vulkan)"
      else
        info "Graphics: Vulkan waits for the VM's driver, which this run does not build: OmacVM in the VM: r on Graphics, or omacvm graphics --vm \"$VM\" vulkan"
      fi
    fi
  fi
  # Its VA-API shim keeps AV1 to Chromium-based browsers (FFmpeg's AV1 cannot
  # go to the Mac's decoder): the app may offer AV1 to this VM.
  gssh "$IP" "test -x /usr/local/lib/dri/omacvm_drv_video.so" < /dev/null 2>/dev/null &&
    echo av1 > "$d/video-decode"
  # FullPanel (src/lib/notch.sh, #339): the VM's side can put its bar in the
  # strip itself: Omanotch on, and its copy in the VM has the bar's FullPanel
  # mode and a notchcast that stays off for such a start (its bar is set up
  # at the next login at the latest). The app starts FullPanel only then.
  if on omanotch && gssh "$IP" "grep -qs notchPanelParse $S/omanotch/guest/bar/apply-patch.py &&
       grep -qs OMACVM_FULLPANEL $S/omanotch/guest/systemd/notchcast.service" < /dev/null 2>/dev/null; then
    : > "$d/fullpanel-ready"
  else
    rm -f "$d/fullpanel-ready"
  fi
  # Skip the notch (src/lib/notch.sh): the VM's Omanotch bar can lay its
  # items out on both sides of the housing. The app's switch says so without.
  if on omanotch && gssh "$IP" "grep -qs notchSkipPlace $S/omanotch/guest/bar/apply-patch.py" < /dev/null 2>/dev/null; then
    : > "$d/notch-skip-ready"
  else
    rm -f "$d/notch-skip-ready"
  fi
  # Full-screen apps use the notch strip (#890): the bar reads the app's word.
  if on omanotch && gssh "$IP" "grep -qs notchAppsUpdate $S/omanotch/guest/bar/apply-patch.py" < /dev/null 2>/dev/null; then
    : > "$d/notch-apps-ready"
  else
    rm -f "$d/notch-apps-ready"
  fi
fi

# Touch ID turned on by this run: whether it works now, and an app that needs
# its own switch for it (omacvm-touchid-apps in the VM: 1Password). Asked
# from the VM itself, so "ready" means its key and PAM line are there.
if on touch-id && [[ ${PREV[$(feature_index touch-id)]} != on ]] && (( TOKEN && NAMED )); then
  tid=$(gssh "$IP" "test -s /etc/omacvm/touchid-key && grep -qs 'pam_exec.so .*omacvm-touchid' /etc/pam.d/sudo && echo ready
    if [ -x /usr/lib/omacvm/omacvm-touchid-apps ]; then
      sudo -u '$U' env HOME=\"\$(getent passwd '$U' | cut -d: -f6)\" /usr/lib/omacvm/omacvm-touchid-apps 2>/dev/null
    fi" < /dev/null 2>/dev/null || true)
  if [[ $(head -1 <<<"$tid") != ready ]]; then
    info "Touch ID: not set up in the VM (see above); the password keeps working"
  elif [[ $TYPE == app ]] && td=$(app_dir "$VM" 2>/dev/null) && app_running_dir "$td" &&
       { rc=0; app_touchid_port "$td" || rc=$?; (( rc == 1 )); }; then
    # Started by OmacVM.app 3.0.3 or older: the port comes with the next start.
    info "Touch ID: on - restart the VM once to finish (shut it down, then start it again)"
  else
    info "Touch ID is ready: try sudo -v in an Omarchy terminal"
  fi
  while IFS=$'\t' read -r _ st title text; do
    if [[ $st == off && -n $title ]]; then info "Touch ID: $title: $text"; fi
  done < <(tail -n +2 <<<"$tid")
fi
log "done$( [[ -n $had && $had != "$now" ]] && echo " (OmacVM $had -> $now)"): kernel, memory and keyboard changes apply after a reboot of the VM"
