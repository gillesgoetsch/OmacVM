#!/bin/bash
# omacvm update [--vm NAME [--vm-type T]] [--no-pull] [--commit C] [--transaction] [--yes]
# [--allow-downgrade] [--kernel]: OmacVM up to date everywhere. This checkout
# (install.sh's goes to the newest release; another clean clone: git pull),
# the Mac side that is installed (Omanotch with it), OmacVM.app when it is
# installed and a newer one is published (not while it runs), then OmacVM in
# every running VM that has it (or only --vm NAME; a stopped one is started).
# Each VM keeps its feature choices. Stopped VMs are listed, not started. Only
# VMs OmacVM set up from this Mac (their SSH host key is remembered, or OmacVM
# built them) get the update, and with it the Bridge's token.
# --commit C (the control centre's update, the commit of a release manifest the
# Bridge verified): this checkout moves to C, only forward, instead of git pull.
# --transaction: each VM as omacvm apply --transaction (exit code 4: that VM
# failed and went back to what it had). --yes: no questions (as apply --yes).
# A VM with a newer OmacVM than this omacvm (after the pull): nothing is
# updated, not the Mac side either (exit 3); --allow-downgrade puts this
# version into it on purpose. --kernel: a newer memory-optimized kernel is
# built without asking (as apply --kernel; otherwise asked in a terminal).
# A retired Parallels, UTM or VMware Fusion VM (src/lib/retired.sh) is never
# updated or reached: --vm NAME for one brings only the Mac's helpers up to
# this OmacVM (so they stop serving it at once), then stops with exit 3 and
# says so; without --vm each one is named and left as it is.
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
source "$R/src/lib/mac.sh"
source "$R/src/lib/vm.sh"
source "$R/src/lib/omarchy-move.sh"
VM=""; TYPE=""; PULL=1; ARGS=("$@"); COMMIT=""; APPLY_ARGS=()
while (( $# )); do
  case $1 in
    --vm) VM=$2; shift 2 ;;
    --vm-type) TYPE=$2; shift 2 ;;
    --no-pull) PULL=0; shift ;;
    --commit) COMMIT=$2; shift 2
              [[ $COMMIT =~ ^[0-9a-f]{40}$ ]] || { echo "omacvm update: --commit: 40 hex digits" >&2; exit 2; } ;;
    --transaction) APPLY_ARGS+=(--transaction); shift ;;
    --yes|-y) APPLY_ARGS+=(--yes); shift ;;
    --allow-downgrade) APPLY_ARGS+=(--allow-downgrade); export OMACVM_ALLOW_DOWNGRADE=1; shift ;;
    --kernel) APPLY_ARGS+=(--kernel); shift ;;
    -h|--help) sed -n '2,25s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "omacvm update: unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done
export OMA_KEY=~/.ssh/omacvm
# A retired VM (--vm NAME): OLD is its app. Nothing reaches the VM.
old=""
if [[ -n $VM ]]; then
  list=$(vms_list "$VM")
  if [[ -n $TYPE ]] && route_retired "$TYPE"; then
    old=$(awk -F'\t' -v n="$VM" -v t="$TYPE" '$1 == n && $2 == t { print $2; exit }' <<<"$list")
    [[ -n $old ]] || { echo "omacvm update: no $(retired_name "$TYPE") VM of OmacVM's named '$VM'" >&2; exit 2; }
  elif [[ -z $TYPE ]] && ! awk -F'\t' -v n="$VM" '$1 == n && $2 == "app" { f = 1 } END { exit !f }' <<<"$list"; then
    old=$(awk -F'\t' -v n="$VM" '$1 == n && $3 == "retired" { print $2; exit }' <<<"$list")
  fi
fi

# ---------- a VM with a newer OmacVM ----------
# Each VM gets this omacvm's OmacVM (apply), and the Mac its helpers: never an
# older one over a newer one by mistake (#233). Asked before anything changes,
# of the VMs this run updates: the running ones OmacVM set up from this Mac,
# or --vm NAME (stopped: an OmacVM.app VM's folder says its version; another
# one is asked by apply once it runs). NEWER: the names. MOVING: OmacVM.app
# VMs whose move to Omarchy 4.5 is not over (skipped; --vm NAME stops: move_stop).
newer_vms() {   # VM TYPE (VM empty: the running ones)
  local name type state v d ip p
  now=$(cat "$R/src/VERSION"); newer=(); moving=()
  while IFS=$'\t' read -r name type state _; do
    [[ -n $name ]] || continue
    if [[ -n $1 ]]; then
      [[ $name == "$1" && ( -z $2 || $type == "$2" ) ]] || continue
    else
      [[ $state == running ]] || continue
    fi
    v=""
    if [[ $type == app ]] && d=$(app_dir "$name" 2>/dev/null); then
      v=$(head -n1 "$d/omacvm-version" 2>/dev/null) || v=""
      # Its move to Omarchy 4.5 is not over: --vm NAME stops here, else it is skipped below.
      move_open "$d" && { moving+=("$name"); continue; }
    fi
    if [[ $state == running ]] && ip=$(vm_find_ip "$name" "$type" 3 2>/dev/null); then
      vm_pin "$name" "$type"
      [[ -n $1 || -s $OMA_PIN ]] || continue
      p=$(vm_probe "$ip" | sed -n 's/^OMACVM_VERSION=//p') && [[ -n $p ]] && v=$p
    fi
    if [[ -n $v ]] && omacvm_downgrade update "'$name'" "$v" "$now"; then newer+=("$name"); fi
  done < <(vms_list)
  (( ${#newer[@]} == 0 ))
}
move_stop() {
  [[ -n $VM ]] && (( ${#moving[@]} )) || return 0
  failed_part "" "$(move_open_text "$VM"): nothing was updated" mac
  exit 3
}
newer_stop() {
  failed_part "" "$(printf '%s, ' "${newer[@]}" | sed 's/, $//') has a newer OmacVM than this omacvm ($now): nothing was updated" mac
  exit 3
}

# ---------- the Mac ----------
# A helper that does not build keeps its last build running; the VMs still
# get this OmacVM (a VM left older than the Mac could not switch features
# until it is updated), and the run ends failed, naming the helper.
mac_side() {
  local args=() mrc=0 h MAC_FAILED
  launchctl print "gui/$(id -u)/$(omacvm_label bridge)" >/dev/null 2>&1 || args+=(--no-bridge)
  if launchctl print "gui/$(id -u)/$(omacvm_label gestures)" 2>/dev/null | grep -q -- --keys-only; then args+=(--keys-only)
  elif ! launchctl print "gui/$(id -u)/$(omacvm_label gestures)" >/dev/null 2>&1; then args+=(--skip-gestures); fi
  launchctl print "gui/$(id -u)/$(omacvm_label omanotch)" >/dev/null 2>&1 && args+=(--omanotch)
  step mac "the Mac side"
  log "OmacVM on the Mac"
  MAC_FAILED=$(mktemp -t omacvm-mac); mac_failed=()
  OMACVM_MAC_FAILED_FILE=$MAC_FAILED "$R/src/mac/install.sh" ${args[@]+"${args[@]}"} || mrc=$?
  if (( mrc == 5 )); then
    while IFS= read -r h; do [[ -n $h ]] && mac_failed+=("$h"); done < "$MAC_FAILED"
  elif (( mrc )); then
    mac_failed+=("the Mac side")
  fi
  rm -f "$MAC_FAILED"
}
mac_failure() {   # the failed line for the control centre, last (it shows the last one)
  (( ${#mac_failed[@]} )) || return 0
  local what
  what="$(printf '%s, ' "${mac_failed[@]}" | sed 's/, $//') did not build on the Mac"
  [[ ${mac_failed[0]} == "the Mac side" ]] && what="the Mac side did not install"
  failed_part "$(mac_helper_feature "${mac_failed[0]}")" "$what" mac
  echo "omacvm update: $what (see above; what was installed before keeps running). omacvm update tries again" >&2
}

# ---------- a retired VM ----------
# Never updated or reached. The Mac's helpers come up to this OmacVM all the
# same (not the checkout, the app or any VM): an update job from that VM's
# control centre, run by a 3.3 Bridge once its checkout moved here, leaves
# 3.4's helpers running, which answer that VM with the move text only. Without
# that the 3.3 helpers kept serving it, and the 3.3 Bridge, no longer finding
# it in this omacvm's list, ran omacvm vms again whenever it asked.
if [[ -n $old ]]; then
  OMA_STEPS=1; more=""; served=""
  if ! newer_vms "" ""; then
    info "$(printf '%s, ' "${newer[@]}" | sed 's/, $//') has a newer OmacVM than this omacvm ($now): the Mac's helpers were left as they are"
  else
    mac_side
    if (( ${#mac_failed[@]} )); then mac_failure
    else more="This Mac's helpers were updated and no longer serve it."; served=", the Mac's helpers no longer serve it"; fi
  fi
  failed_part "" "'$VM' is a $(retired_name "$old") VM: OmacVM $RETIRED_IN retired that route; the VM was not changed$served. Move to OmacVM.app" mac
  retired_stop "$VM" "$old" "$more"
fi

# Steps for the control centre's progress (one VM: its apply's three follow).
OMA_STEPS=$(( ${#COMMIT} ? 3 : 2 ))
[[ -n $VM ]] && OMA_STEPS=$((OMA_STEPS + 3))

# ---------- this checkout ----------
[[ -n $COMMIT ]] && step release "the release"
# OmacVM.app's copy (no checkout; COMMIT from build-app.sh): the app updates
# itself, and this copy with it.
if [[ ! -e $R/.git && -f $R/COMMIT ]]; then
  if [[ -n $COMMIT && $(cat "$R/COMMIT") != "$COMMIT" ]]; then
    failed_part "" "update OmacVM.app first: u in the control centre does it, or Check Now in OmacVM on the Mac" mac
    die "this Mac's OmacVM is OmacVM.app's own: update OmacVM.app first (u in the control centre, or Check Now in OmacVM on the Mac)"
  fi
elif [[ -n $COMMIT && $(git -C "$R" rev-parse HEAD) != "$COMMIT" ]]; then
  [[ -z $(git -C "$R" status --porcelain --untracked-files=no) ]] || die "this checkout has local changes: not moved to the release ($R)"
  log "OmacVM: the release (${COMMIT:0:12})"
  git -C "$R" fetch -q --tags origin || die "git fetch failed in $R"
  git -C "$R" cat-file -e "$COMMIT^{commit}" 2>/dev/null || die "the release's commit is not in $R's origin"
  git -C "$R" merge-base --is-ancestor HEAD "$COMMIT" || die "the release is not ahead of this checkout: not moved"
  git -C "$R" merge -q --ff-only "$COMMIT" || die "git merge failed in $R"
  exec "$R/omacvm" update --no-pull ${ARGS[@]+"${ARGS[@]}"}
elif [[ -z $COMMIT ]] && (( PULL )) && "$R/src/lib/follow-release.sh" --check "$R"; then
  # install.sh's checkout: the newest release (#291), not main.
  log "OmacVM: the newest release"
  frc=0; out=$("$R/src/lib/follow-release.sh" "$R") || frc=$?
  (( frc == 2 )) && die "${out:-the newest release: git failed in $R}"
  info "$out"
  (( frc )) || exec "$R/omacvm" update --no-pull ${ARGS[@]+"${ARGS[@]}"}
elif [[ -z $COMMIT ]] && (( PULL )) && git -C "$R" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
  if [[ -n $(git -C "$R" status --porcelain --untracked-files=no) ]]; then
    info "this checkout has local changes: not pulling ($R)"
  else
    before=$(git -C "$R" rev-parse HEAD)
    log "OmacVM: git pull"
    git -C "$R" pull -q --ff-only || die "git pull failed in $R"
    if [[ $(git -C "$R" rev-parse HEAD) != "$before" ]]; then
      info "$(cat "$R/src/VERSION"): $(git -C "$R" log --oneline "$before..HEAD" | wc -l | tr -d ' ') new commits"
      exec "$R/omacvm" update --no-pull ${ARGS[@]+"${ARGS[@]}"}
    fi
    info "already up to date ($(cat "$R/src/VERSION"))"
  fi
fi

# ---------- a VM with a newer OmacVM or a move not over, then the Mac ----------
newer_vms "$VM" "$TYPE" || { move_stop; newer_stop; }
move_stop
mac_side

# ---------- OmacVM.app ----------
step app "OmacVM.app"
# The version that goes with this OmacVM, from its release (curl: no
# quarantine). Not while the app is open: it may run a VM.
# Not from OmacVM.app's own copy: the app updates itself (Check Now, or u in
# the control centre), and app_bundle may name another copy of it.
if [[ -z ${OMACVM_APP_COPY:-} ]] && app=$(app_bundle); then
  have=$(app_version "$app"); want=$(cat "$R/src/VERSION")
  if app_version_lt "$have" "$want"; then
    # awk reads to the end: an early exit would stop app_list with SIGPIPE.
    running=$(app_list | awk -F'\t' '$3 == "running" && !f { print $1; f = 1 }')
    if app_own_build "$app"; then
      info "OmacVM.app $have is a build of your own, signed with your certificate: not updated. Build $want the same way"
    elif [[ -n $running ]]; then
      info "OmacVM.app: '$running' runs in it, not updated ($have; $want is out). Shut the VM down, then: omacvm update"
    # The app's path as it is (pgrep -f took it as a regex: "Omarchy (2).app").
    elif procs=$(ps -ax -o args= 2>/dev/null) && [[ $procs == *"$app/Contents/"* ]]; then
      info "OmacVM.app is open, not updated ($have; $want is out). Quit it, then: omacvm update"
    elif ! app_published "$want"; then
      info "OmacVM.app $have: no download for $want yet"
    else
      log "OmacVM.app $have -> $want"
      app_install "$want" "$app" >/dev/null || failed_app=1
    fi
  fi
fi

# ---------- the VMs ----------
if [[ -n $VM ]]; then
  rc=0; OMACVM_STEP_BASE=$OMA_STEP OMACVM_STEP_OF=$OMA_STEPS "$R/src/cmd/apply.sh" --vm "$VM" ${TYPE:+--vm-type "$TYPE"} --no-mac ${APPLY_ARGS[@]+"${APPLY_ARGS[@]}"} || rc=$?
  # The VM's own failure says more; with none, the Mac's.
  if (( rc == 0 && ${#mac_failed[@]} )); then mac_failure; exit 1; fi
  exit $rc
fi
done_any=0; stopped=(); retired=(); failed=()
while IFS=$'\t' read -r name type state _; do
  [[ -n $name ]] || continue
  if [[ $state == retired ]]; then retired+=("'$name' ($(retired_name "$type"))"); continue; fi
  if [[ $state != running ]]; then stopped+=("$name"); continue; fi
  if [[ $type == app ]] && d=$(app_dir "$name" 2>/dev/null) && move_open "$d"; then info "$(move_open_text "$name"); not updated"; continue; fi
  ip=$(vm_find_ip "$name" "$type" 3 2>/dev/null) || continue
  vm_pin "$name" "$type"
  # Not reachable with OmacVM's key (another OS, no OmacVM, or another host
  # key): say why for the last one, then go on with the other VMs.
  perr=$(mktemp -t omacvm-update)
  if ! v=$(OMA_PROBE_ERR=$perr vm_probe "$ip" | sed -n 's/^OMACVM_VERSION=//p'); then
    [[ $(ssh_failure_why "$ip" "$perr") == "hostkey "* ]] &&
      info "VM '$name': another SSH host key, not updated (rebuilt? omacvm apply --vm $(printf %q "$name") --reset-host-key)"
    rm -f "$perr"
    continue
  fi
  rm -f "$perr"
  [[ -n $v ]] || continue
  if [[ ! -s $OMA_PIN ]]; then
    info "VM '$name' says it has OmacVM $v, but OmacVM has not set it up from this Mac yet: omacvm update --vm $(printf %q "$name")"
    continue
  fi
  log "VM '$name' (OmacVM $v)"
  "$R/src/cmd/apply.sh" --vm "$name" --vm-type "$type" --ip "$ip" --no-mac ${APPLY_ARGS[@]+"${APPLY_ARGS[@]}"} < /dev/null || failed+=("$name")
  done_any=1
done < <(vms_list)
(( done_any )) || info "no running VM with OmacVM"
if (( ${#stopped[@]} )); then
  info "not running, so not updated: $(printf '%s, ' "${stopped[@]}" | sed 's/, $//')"
  info "start one and run: omacvm update --vm NAME"
fi
if (( ${#retired[@]} )); then
  for r in "${retired[@]}"; do info "$r: retired in OmacVM $RETIRED_IN, not updated; nothing in it was changed"; done
  info "Those retired VMs keep running with their OmacVM 3.3; OmacVM no longer updates, repairs or switches anything in them."
  info "The Mac's helpers from $RETIRED_IN no longer serve them: no Bridge bar items (Wi-Fi, Bluetooth, audio), media keys, wallpaper or time zone, no gestures or scroll momentum, no Omanotch, no camera and battery (UTM, VMware Fusion); Touch ID asks for the password, the control centre shows how to move. The VM app's own features keep working."
  info "Move to OmacVM.app: omacvm build makes a new VM, then copy your files over ($RETIRED_URL)"
fi
(( ${failed_app:-0} )) && failed+=("OmacVM.app")
(( ${#mac_failed[@]} )) && { mac_failure; failed+=("the Mac side"); }
if (( ${#failed[@]} )); then
  echo "omacvm update: failed in $(printf '%s, ' "${failed[@]}" | sed 's/, $//') (see above)" >&2
  exit 1
fi
