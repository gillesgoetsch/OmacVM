#!/bin/bash
# omacvm check: is every OmacVM feature in place and working, on the Mac and
# in a running OmacVM.app VM? Read-only; run it after a build or an apply, or
# whenever something seems off:
#   omacvm check [--vm NAME | --ip IP] [--vm-type app] [--user NAME] [--key PRIVATE_KEY]
#                [--json] [--mac-only]
# VM, user and key as in omacvm apply (a stopped VM is not started). One line
# per feature (ok / WARN / FAIL / skip); exits 1 if anything failed (WARN:
# works, but on a fallback). The desktop user must be logged in to the VM.
# --mac-only: the Mac's side for that VM, not the checks inside it.
# --json: {"vm", "type", "ip", "ok", "checks": [{"section", "name", "status"
# (ok, warn, fail, skip), "detail", "needs_human", "feature"}]}; needs_human =
# only a person can fix it (a macOS permission: the detail says where); feature = the features.tsv name the check belongs to
# ("" = the Mac or VM in general).
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
VM=""; IP=""; TYPE=""; U=""; KEY=~/.ssh/omacvm; JSON=0; MAC_ONLY=0
while (( $# )); do
  case $1 in
    --vm) VM=$2; shift 2 ;;
    --ip) IP=$2; shift 2 ;;
    --vm-type) TYPE=$2; shift 2 ;;
    --user) U=$2; shift 2 ;;
    --key) KEY=$2; shift 2 ;;
    --json) JSON=1; shift ;;
    --mac-only) MAC_ONLY=1; shift ;;
    -h|--help) sed -n '2,15s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "omacvm check: unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done
source "$R/src/lib/mac.sh"
source "$R/src/lib/vm.sh"
source "$R/src/lib/features.sh"
source "$R/src/lib/graphics.sh"
source "$R/src/lib/notch.sh"
source "$R/src/lib/mac-setup.sh"
source "$R/src/lib/bridge-lookup.sh"
source "$R/src/lib/setup.sh"   # tier_best_mem, mem_warning (the Best tier)
export OMA_KEY=$KEY
# stop RC MESSAGE: no VM to check. With --json also the JSON, one failed check.
stop() {
  if (( JSON )); then
    printf '{"vm": %s, "type": %s, "ip": "", "ok": false, "checks": [\n  {"section": "Mac", "name": "VM", "status": "fail", "detail": %s, "needs_human": false, "feature": ""}\n]}\n' \
      "$( [[ -n $VM ]] && json_str "$VM" || echo null)" "$( [[ -n $TYPE ]] && json_str "$TYPE" || echo null)" "$(json_str "$2")"
  fi
  echo "omacvm check: $2" >&2
  exit "$1"
}
if [[ -z $IP ]]; then
  # resolve_vm exits when it cannot tell which VM: in a subshell, to say so.
  err=$(mktemp)
  r=$(resolve_vm 2>"$err" && printf '%s\t%s\t%s' "$VM" "$TYPE" "$IP"); rc=$?
  msg=$(sed 's/^omacvm: //' "$err"); rm -f "$err"
  # A retired VM: retired_stop's JSON as it is (src/lib/retired.sh).
  [[ $rc == 3 && $r == '{"error": "route-retired"'* ]] && { echo "$r"; exit 3; }
  (( rc == 0 )) || stop "$rc" "${msg:-no VM}"
  IFS=$'\t' read -r VM TYPE IP <<<"$r"
  # An app VM whose fast network did not come up has no address: say why.
  if [[ -z $IP && $TYPE == app ]] && d=$(app_dir "$VM") && app_running_dir "$d" &&
     n=$(head -1 "$d/logs/network" 2>/dev/null) && [[ $n == vmnet-down* ]]; then
    stop 1 "fast network: ${n#vmnet-down }"
  fi
  [[ -n $IP ]] || stop 1 "'$VM' is off, nothing was started (start it, or omacvm apply --vm \"$VM\" starts it)"
fi
if [[ -z $TYPE ]]; then
  TYPE=$(vm_type "$VM" 2>/dev/null) || stop 1 "no OmacVM.app VM named '$VM' (or pass --vm-type app and --ip)"
fi
if route_retired "$TYPE"; then
  # retired_stop says it (JSON with --json) and exits 3.
  retired_stop "$VM" "$TYPE"
fi
[[ $TYPE == app ]] || stop 2 "--vm-type app (the only one)"
[[ -n $IP ]] || IP=$(app_ip "$VM") || stop 1 "OmacVM.app VM '$VM' is not running"
# QEMU's user network reaches the Mac's 127.0.0.1 as 10.0.2.2; on its fast
# network (vmnet) the Mac is 192.168.77.1.
if [[ $IP == 127.0.0.1:* ]]; then HOST=127.0.0.1; else HOST=192.168.77.1; fi
export OMA_KEY=$KEY

fails=0; ROWS=""; SECTION=Mac; FEATURE=""   # FEATURE: what the next lines belong to
# ROWS: one check per line, fields split by US (\037): unlike a tab, read
# keeps an empty field.
US=$'\037'
# line STATUS LABEL NAME DETAIL [human]
line() {
  if (( JSON )); then ROWS+="$1$US$SECTION$US$3$US$4$US${5:+1}$US$FEATURE"$'\n'
  else printf '  %-5s %-24s %s\n' "$2" "$3" "$4"; fi
}
ok()   { line ok ok "$1" "${2:-}"; }
bad()  { line fail FAIL "$1" "${2:-}" "${3:-}"; fails=$((fails + 1)); }
skip() { line skip skip "$1" "${2:-}" "${3:-}"; }
# warn: works, but not as it should; does not fail the check.
warn() { line warn WARN "$1" "${2:-}" "${3:-}"; }
say_() { (( JSON )) || echo "$@"; }
json_out() {   # the collected rows as JSON
  local first=1 st sec name detail human feature
  printf '{"vm": %s, "type": "%s", "ip": %s, "ok": %s, "checks": [' "$(json_str "${VM:-}")" "$TYPE" "$(json_str "${IP:-}")" "$1"
  while IFS=$US read -r st sec name detail human feature; do
    [[ -n $st ]] || continue
    printf '%s\n  {"section": %s, "name": %s, "status": "%s", "detail": %s, "needs_human": %s, "feature": %s}' \
      "$( ((first)) || echo ,)" "$(json_str "$sec")" "$(json_str "$name")" "$st" "$(json_str "$detail")" \
      "$( [[ $human == 1 ]] && echo true || echo false)" "$(json_str "$feature")"
    first=0
  done <<<"$ROWS"
  printf '\n]}\n'
}
# The helpers' LaunchAgent labels (org.omacvm.test.* for a test HOME: src/lib/labels.sh).
L_BRIDGE=$(omacvm_label bridge) L_GESTURES=$(omacvm_label gestures)
# The Bridge and Gestures by their process, whichever job started it: their
# LaunchAgent, or macOS itself after a grant (#331); the rest by its LaunchAgent.
HELPER_ID=""
[[ ${OMACVM_TEST_IDENTITY:-} == 1 ]] && HELPER_ID="test"
running() {
  case $1 in
    "$L_BRIDGE") [[ -n $(helper_pid bridge $HELPER_ID) ]] ;;
    "$L_GESTURES") [[ -n $(helper_pid gestures $HELPER_ID) ]] ;;
    *) launchctl print "gui/$(id -u)/$1" 2>/dev/null | grep -q 'state = running' ;;
  esac
}
# The test identity (OMACVM_TEST_IDENTITY=1): its own helpers (started with open,
# no LaunchAgent) on their own ports.
BRIDGE_PORT=47831 GESTURES_PORT=47830
if [[ ${OMACVM_TEST_IDENTITY:-} == 1 ]]; then
  BRIDGE_PORT=47931 GESTURES_PORT=47930
  running() {
    case $1 in
      "$L_BRIDGE") [[ -n $(helper_pid bridge test) ]] ;;
      "$L_GESTURES") [[ -n $(helper_pid gestures test) ]] ;;
      *) return 1 ;;
    esac
  }
fi
# listeners PORT: the addresses something listens on for that port
listeners() { lsof -nP -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { sub(/:[0-9]+$/, "", $9); print $9 }' | sort -u | tr '\n' ' '; }
last_line() { grep -E "$2" "$1" 2>/dev/null | tail -1 | sed 's/^.*omacvm-[a-z]*: //'; }
# fp_mb PID: its footprint in MB, Activity Monitor's Memory (src/lib/footprint.py:
# proc_pid_rusage, no task port, the process runs on); status 1 without a python3
# that runs here without asking (src/lib/tools.sh) or when the PID is gone.
fp_mb() { local py; py=$(tools_python) || return 1; "$py" -I "$R/src/lib/footprint.py" "$1" 2>/dev/null; }

say_ "Mac"
L=~/Library/Logs
BRIDGE_LOG=$L/omacvm-bridge.log GESTURES_LOG=$L/omacvm-gestures.log
# The test identity's helpers log there (src/mac/install.sh starts them so).
[[ ${OMACVM_TEST_IDENTITY:-} == 1 ]] && BRIDGE_LOG=$L/omacvm-test-bridge.log GESTURES_LOG=$L/omacvm-test-gestures.log
# Only what the running helpers wrote: a log from a process before them (one
# macOS started again writes nowhere, 3.0.13) says nothing about them (#331).
LOGS_NOW=$(mktemp -d)
trap 'rm -rf "$LOGS_NOW"' EXIT
BRIDGE_PID=$(helper_pid bridge $HELPER_ID) GESTURES_PID=$(helper_pid gestures $HELPER_ID) BRIDGE_OLD="" GESTURES_OLD=""
if [[ -n $BRIDGE_PID ]]; then
  helper_log "$BRIDGE_PID" "$BRIDGE_LOG" > "$LOGS_NOW/bridge" || BRIDGE_OLD=$BRIDGE_PID
  BRIDGE_LOG=$LOGS_NOW/bridge
fi
if [[ -n $GESTURES_PID ]]; then
  helper_log "$GESTURES_PID" "$GESTURES_LOG" > "$LOGS_NOW/gestures" || GESTURES_OLD=$GESTURES_PID
  GESTURES_LOG=$LOGS_NOW/gestures
fi
# OmacVM.app on the fast network: 192.168.77.1 being up proves little (it
# stays while any app VM uses it). The app must still say vmnet (it watches
# the link the whole run), the VM's address must route to a Mac interface
# with 192.168.77.1, and the VM must answer there.
fast_net_down() {   # -> why, when the VM's fast network is not working
  local d n ifc
  d=$(app_dir "$VM" 2>/dev/null); n=$(head -1 "$d/logs/network" 2>/dev/null)
  [[ $n == vmnet ]] || { echo "${n:-the app did not say which network it took}"; return 0; }
  ifc=$(route -n get "$IP" 2>/dev/null | awk '/interface:/ { print $2 }')
  [[ -n $ifc ]] && ifconfig "$ifc" 2>/dev/null | grep -q "inet 192.168.77.1 " ||
    { echo "no Mac interface with 192.168.77.1 leads to the VM's $IP"; return 0; }
  ping -c 1 -t 3 -q "$IP" >/dev/null 2>&1 || { echo "the VM does not answer at $IP"; return 0; }
  return 1
}
if [[ $TYPE == app && $HOST == 192.168.77.1 ]] && why=$(fast_net_down); then
  bad "VM network" "the fast network is not working: $why (omacvm-netd's log: /var/log/org.omacvm.netd.log)"
  (( JSON )) && json_out false
  exit 1
fi
if ! ifconfig | grep -q "inet $HOST "; then
  bad "VM network" "$HOST is not up on this Mac: start the VM, then run omacvm check again"
  (( JSON )) && json_out false
  exit 1
fi
[[ -n ${OMA_PIN:-} || -z ${VM:-} ]] || vm_pin "$VM" "$TYPE"   # --ip alone: no key kept (DHCP reuses addresses)
ssh_ok=0; (wait_ssh "$IP" 30) >/dev/null 2>&1 || ssh_ok=$?
if (( ssh_ok == 3 )); then
  bad "SSH" "$IP answers with another SSH host key than the one OmacVM remembered (rebuilt? omacvm apply ${OMA_PIN_ARGS:-} --reset-host-key)"
  (( JSON )) && json_out false; exit 1
elif (( ssh_ok )); then
  bad "SSH" "no SSH to $IP with $KEY (omacvm apply shows how to let OmacVM in)"; (( JSON )) && json_out false; exit 1
fi
[[ -n $U ]] || U=$(vm_probe "$IP" | sed -n 's/^OMACVM_USER=//p')
# What was chosen at setup for this VM (defaults for VMs from before the choices).
envf=$(gssh "$IP" cat /etc/omacvm/env 2>/dev/null)
feat() { local v; v=$(sed -n "s/^OMACVM_FEATURE_$1=//p" <<<"$envf" | tail -1); echo "${v:-${2:-on}}"; }
BRIDGE=$(feat bridge); GESTURES=$(feat gestures); GLIDE=$(feat scroll_momentum "$(feat glide off)")
# OmacVM.app's fast network: its fast-network file is the switch (the app's
# button and omacvm enable/disable both set it).
FAST_NET=$(feat fast_network off)
if [[ $TYPE == app ]] && d=$(app_dir "$VM" 2>/dev/null); then [[ -s $d/fast-network ]] && FAST_NET=on || FAST_NET=off; fi

# OmacVM's record of the features against the VM as it is (src/lib/features.sh):
# what was switched outside OmacVM (the app's Fast network button, an SDDM
# autologin file OmacVM did not write) keeps its real state, and the record
# is fixed to match; an OmacVM.app VM's record (its features file) and the
# VM's copy (/etc/omacvm/env) should say the same.
probe=$(vm_probe "$IP")
if [[ -n $(sed -n 's/^OMACVM_VERSION=//p' <<<"$probe") ]]; then
  features_load
  rd=""; [[ $TYPE == app && -n ${VM:-} ]] && { rd=$(app_dir "$VM" 2>/dev/null) || rd=""; }
  features_read_env "$probe"; COPY=("${FV[@]}")
  features_read_record "$rd"; REC=("${FV[@]}")
  features_real "$probe" "$rd"
  if [[ -n ${DRIFT[*]+x} ]]; then
    # A newer OmacVM's record is not this one's to write (it knows other features, #233).
    if version_lt "$(cat "$R/src/VERSION")" "$(sed -n 's/^OMACVM_VERSION=//p' <<<"$probe")"; then
      fx="not fixed: the VM has a newer OmacVM than this omacvm"
    elif features_record_fix "$IP" "$rd"; then fx="fixed the record"; else fx="could not fix the VM's copy (/etc/omacvm/env)"; fi
    for d in "${DRIFT[@]}"; do
      FEATURE=${d%%$'\t'*}
      dl=$(DRIFT=("$d"); features_drift_lines "$fx")
      [[ -n $dl ]] || continue   # only the VM's copy was behind the record: fixed, nothing to say
      if [[ $fx == fixed* ]]; then ok "record" "$dl"
      else warn "record" "$dl"; fi
    done
    COPY=("${FV[@]}"); REC=("${FV[@]}")
  fi
  if [[ -n $rd && -f $rd/features ]]; then
    for ((i = 0; i < ${#FN[@]}; i++)); do
      [[ ${REC[$i]} == "${COPY[$i]}" ]] && continue
      FEATURE=${FN[$i]}
      warn "record" "${FTITLE[$i]}: ${REC[$i]} in OmacVM's record (the VM's features file), ${COPY[$i]} in the VM's copy: omacvm apply --vm \"$VM\" brings them together"
    done
  fi
  FEATURE=""
fi

FEATURE=fast-network
# OmacVM.app's fast network: the service on the Mac, and which network this
# start of the VM took (the app writes it to logs/network).
netd_said() {   # omacvm-netd's last refusal or failure of the last 10 minutes, as "; omacvm-netd: ..."
  local l t
  l=$(grep -E 'refused|failed|did not|kept failing|stopped' /var/log/org.omacvm.netd.log 2>/dev/null | tail -1)
  t=$(date -j -f '%Y-%m-%d %H:%M:%S' "${l:0:19}" +%s 2>/dev/null) || return 0
  (( $(date +%s) - t < 600 )) && printf '; %s' "$(cut -d' ' -f3- <<<"$l")"
  return 0
}
if [[ $TYPE == app ]]; then
  d=$(app_dir "$VM" 2>/dev/null); net=$(head -1 "$d/logs/network" 2>/dev/null)
  # The switch (fast-network) says how the NEXT start goes; this start keeps
  # the network it took (logs/network).
  if [[ $FAST_NET == on ]]; then
    st=$("$R/src/net/mac/install.sh" --status 2>/dev/null)
    upd="omacvm enable fast-network --vm \"$VM\", or Update… under Fast network in OmacVM (macOS asks for your password once); until then the VM starts on QEMU's own network"
    case $(head -1 <<<"$st") in
      ok) ok "fast network service" "omacvm-netd, for this OmacVM.app" ;;
      old) bad "fast network service" "needs an update for this OmacVM.app (it is from another version of the app): $upd" human ;;
      down) bad "fast network service" "installed, but launchd does not run it: sudo launchctl bootstrap system /Library/LaunchDaemons/org.omacvm.netd.plist" human ;;
      stopped) bad "fast network service" "vmnet failed too often in a row, so omacvm-netd stopped trying (each failure costs macOS's vmnet service for good): restart the Mac, or omacvm enable fast-network --vm \"$VM\" again" human ;;
      *) bad "fast network service" "not installed: $upd" human ;;
    esac
    case $net in
      vmnet) ok "fast network" "on (vmnet), the VM is $IP" ;;
      "slirp off") warn "fast network" "on from the VM's next start; this start runs on QEMU's own network (shut the VM down, then start it again)" ;;
      slirp\ fallback*) bad "fast network" "${net#slirp fallback: }$(netd_said)" ;;
      slirp*) bad "fast network" "this start took QEMU's user network: ${net#slirp }" ;;
      vmnet-down*) bad "fast network" "${net#vmnet-down }$(netd_said)" ;;
      *) bad "fast network" "the app did not say which network it took (from before the fast network? omacvm update)" ;;
    esac
    # Networks that came up after macOS's sharing started (a VPN): omacvm-netd
    # translates the VMs' addresses there itself (its VPN NAT).
    nat=$(sed -n 's/^vpn-nat: //p' <<<"$st")
    natlog=$(grep 'VPN NAT' /var/log/org.omacvm.netd.log 2>/dev/null | tail -1)
    natt=$(date -j -f '%Y-%m-%d %H:%M:%S' "${natlog:0:19}" +%s 2>/dev/null || echo 0)
    if [[ $natlog == *"VPN NAT: "* && $natlog != *"removed what"* ]] && (( $(date +%s) - natt < 600 )); then
      bad "VPN NAT" "$(cut -d' ' -f3- <<<"$natlog") (a VPN connected while the VM runs may not work for it)"
    elif [[ -n $nat ]]; then ok "VPN NAT" "omacvm-netd translates the VM's addresses on $nat (came up after macOS's sharing started, e.g. a VPN)"
    elif [[ $net == vmnet ]]; then ok "VPN NAT" "not needed: macOS's sharing covers every network that is up"; fi
  elif [[ $net == vmnet ]]; then ok "fast network" "off from the VM's next start; this start runs on it (vmnet), the VM is $IP"
  else skip "fast network" "off (experimental: omacvm enable fast-network)"; fi
fi

# OmacVM.app: is this Mac set up for the VM (src/lib/mac-setup.sh; the app
# asks the same before each start)? A VM folder copied from another Mac has
# no helpers here and the other Mac's token until Update VM.
HELPER_FIX="src/mac/install.sh"
if [[ $TYPE == app ]] && msd=$(app_dir "$VM" 2>/dev/null); then
  HELPER_FIX="Update VM in OmacVM, or omacvm apply --vm \"$VM\""
  [[ -n ${FN[*]:-} ]] || features_load
  FEATURE=""
  mac_setup_state "$msd"
  case $MS_VERDICT in
    ok) ok "Mac setup" "$MS_TEXT" ;;
    permission) ok "Mac setup" "set up for this Mac: ${MS_NEEDED//|/, } (their permissions: below)" ;;
    none) skip "Mac setup" "$MS_TEXT" ;;
    setup) if [[ $MS_FIX == update-app ]]; then bad "Mac setup" "$MS_TEXT, then Update VM in OmacVM"
           else bad "Mac setup" "$MS_TEXT: $HELPER_FIX"; fi ;;
    login-items) bad "Mac setup" "$MS_TEXT" human ;;
  esac
fi

FEATURE=bridge
if [[ $BRIDGE == on ]]; then
  if running "$L_BRIDGE"; then
    a=$(listeners "$BRIDGE_PORT")
    if [[ " $a " == *" * "* || $a == *0.0.0.0* ]]; then bad "Bridge" "listens on every interface: $a"
    elif [[ " $a " == *" $HOST "* ]]; then
      # The retired routes' addresses (Parallels' and the others' networks, when up) get the move text only.
      b_own="" b_old=""; for b_a in $a; do case $b_a in 127.0.0.1|192.168.77.1) b_own+="$b_a " ;; *) b_old+="$b_a " ;; esac; done
      [[ -n $b_old ]] && b_old=" (${b_old% }: only the move text for retired routes)"
      ok "Bridge" "listening on ${b_own% }$b_old"
    else bad "Bridge" "not listening on $HOST (only: ${a:-nothing})"; fi
  else bad "Bridge" "OmacVM Bridge is not running ($HELPER_FIX)"; fi
  T=$OMA_BRIDGE_SUPPORT/token
  if [[ -s $T ]]; then
    [[ $(stat -f %Lp "$T") == 600 ]] && ok "token" "private (600)" || bad "token" "readable by others: chmod 600"
    # The token only to this user's Bridge (on 127.0.0.1 any Mac program could
    # listen), and through a header file, never on a command line.
    bget() { curl -s -m 3 -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$T")") "http://$HOST:$BRIDGE_PORT$1"; }
    lsof -nP -a -u "$(id -u)" -c omacvm-bridge -iTCP@"$HOST":"$BRIDGE_PORT" -sTCP:LISTEN >/dev/null 2>&1 ||
      { bad "Bridge" "$HOST:$BRIDGE_PORT is not held by this user's OmacVM Bridge: token not sent"; bget() { :; }; }
    st=$(bget /state)
    if jq -e .location_authorized <<<"$st" >/dev/null 2>&1; then ok "Location Services" "granted (Wi-Fi names)"
    else bad "Location Services" "not granted to OmacVM Bridge (System Settings > Privacy & Security > Location Services)" human; fi
    bt=$(bget /bluetooth)
    case $(jq -r '.permission // empty' <<<"$bt" 2>/dev/null) in
      granted) ok "Bluetooth" "granted (connect devices from the VM)" ;;
      "") bad "Bluetooth" "the Bridge does not answer /bluetooth: src/mac/install.sh" ;;
      *) bad "Bluetooth" "not granted to OmacVM Bridge (System Settings > Privacy & Security > Bluetooth)" human ;;
    esac
  else bad "token" "missing ($HELPER_FIX)"; fi
  m=$(last_line "$BRIDGE_LOG" 'media keys: (event tap|waiting|cannot)')
  if [[ $(jq -r '.capture_keys == false' "$OMA_BRIDGE_SUPPORT/config.json" 2>/dev/null) == true ]]; then
    skip "media keys" "off: macOS keeps them (capture_keys false in config.json)"
  elif [[ -n $BRIDGE_OLD ]]; then
    warn "media keys" "not known: the running Bridge (pid $BRIDGE_OLD, started by macOS, not its LaunchAgent) writes no log; omacvm update starts one that does"
  else
    IFS=$'\t' read -r st d <<<"$(media_keys_state "$m")"
    case $st in ok) ok "media keys" "$d" ;; warn) warn "media keys" "$d" ;; *) bad "media keys" "$d" ;; esac
  fi
  # The Bridge says which permissions it has (at start and on each change).
  pm=$(last_line "$BRIDGE_LOG" 'omacvm-bridge: permissions: ')
  [[ -n $BRIDGE_OLD ]] && pm=old
  case $pm in
    "") ;;   # a Bridge from before it said so
    old) warn "Bridge permissions" "not known: the running Bridge (pid $BRIDGE_OLD) writes no log (started by macOS after a grant); omacvm update starts one that does" ;;
    *"Accessibility MISSING"*) bad "Bridge permissions" "Accessibility is off for OmacVM Bridge (the media keys need it): System Settings > Privacy & Security > Accessibility" human ;;
    *"Input Monitoring MISSING"*) warn "Bridge permissions" "Input Monitoring is off for OmacVM Bridge: the brightness keys do nothing with a VM in front (System Settings > Privacy & Security > Input Monitoring)" ;;
    *) ok "Bridge permissions" "${pm#permissions: }" ;;
  esac
  # Dimmer keyboard light steps (config.json); flicker is for a person to judge.
  c=$OMA_BRIDGE_SUPPORT/config.json
  if [[ $(last_line "$BRIDGE_LOG" 'keyboard light: ') == *none* ]]; then
    skip "keyboard light" "this Mac has none (Shift + brightness keys stay macOS's)"
  elif [[ $(jq -r '.keyboard_low_steps == false' "$c" 2>/dev/null) == true ]]; then
    skip "keyboard light" "macOS's 1/16 steps (keyboard_low_steps off in $c)"
  else ok "keyboard light" "4 steps below macOS's lowest (keyboard_low_steps in config.json; off if the keys flicker)"; fi
  # External displays: which ones the brightness keys set while the VM is on
  # them (DDC/CI, an Apple display's own control), and why not.
  # Asked only while the feature is on: the Bridge then reads each display over DDC/CI.
  FEATURE=external-brightness
  if [[ $(feat external_brightness on) != on ]]; then skip "external brightness" "off (omacvm enable external-brightness)"
  else
    ex=""; declare -F bget >/dev/null && ex=$(bget /display/external)
    if ! jq -e .displays <<<"$ex" >/dev/null 2>&1; then bad "external brightness" "the Bridge does not answer /display/external (omacvm update)"
    elif [[ $(jq -r .enabled <<<"$ex") != true ]]; then skip "external brightness" "off on this Mac (external_brightness in $c)"
    elif [[ $(jq '.displays | length' <<<"$ex") == 0 ]]; then skip "external brightness" "no external display connected"
    else
      while IFS=$'\t' read -r name method reason; do
        case $method in
          ddc) ok "brightness: $name" "DDC/CI: the brightness keys set it while the VM is in front on it" ;;
          apple) ok "brightness: $name" "its own control: the brightness keys set it while the VM is in front on it" ;;
          *) skip "brightness: $name" "not settable, $reason: the brightness keys stay as before there" ;;
        esac
      done < <(jq -r '.displays[] | [.name, .method, (.reason // "")] | @tsv' <<<"$ex")
    fi
  fi
  # The Apple logo's light: the mode the Bridge plays on the lid.
  FEATURE=logo-light
  if [[ $(feat logo_light off) != on ]]; then skip "logo light" "off (omacvm enable logo-light)"
  elif [[ $(mac_logo) != yes ]]; then skip "logo light" "this Mac has no lit Apple logo"
  else
    lg=""; declare -F bget >/dev/null && lg=$(bget /logo)
    if lm=$(jq -er 'select(.mode) | [.mode, (.percent // .rate // empty | tostring)] | join(" ")' <<<"$lg" 2>/dev/null); then
      ok "logo light" "plays $lm (omacvm-logo in the VM sets it)"
    elif [[ $(jq -r '.code // empty' <<<"$lg" 2>/dev/null) == off ]]; then skip "logo light" "off on this Mac (logo_light in $c)"
    else bad "logo light" "$(jq -er 'select(.code == "unsupported") | .error' <<<"$lg" 2>/dev/null || echo "the Bridge does not answer /logo") (omacvm update)"; fi
  fi
  FEATURE=bridge
else skip "Bridge" "off (chosen at setup)"; fi
# What the Bridge itself gets when it looks this VM up (src/lib/bridge-lookup.sh):
# this command finding the VM says nothing about it (#884: all ok here while the
# Bridge refused every request). The control centre, Graphics and Touch ID ask
# through it, also with the feature bridge off.
FEATURE=control-centre
[[ $(feat control_centre on) == on ]] || FEATURE=touch-id
if [[ $FEATURE == control-centre || $(feat touch_id off) == on ]]; then
  if ! running "$L_BRIDGE"; then skip "Bridge finds this VM" "not asked: OmacVM Bridge is not running"
  else
    # --mac-only is also what the Bridge runs for the VM's control centre: its
    # log, which can name files on the Mac, stays out of that.
    bl=$BRIDGE_LOG; [[ -z $BRIDGE_OLD ]] && (( ! MAC_ONLY )) || bl=""
    IFS=$'\t' read -r st d <<<"$(bridge_lookup "${VM:-}" "$bl")"
    case $st in ok) ok "Bridge finds this VM" "$d" ;; warn) warn "Bridge finds this VM" "$d" ;; skip) skip "Bridge finds this VM" "$d" ;; *) bad "Bridge finds this VM" "$d" ;; esac
  fi
fi
FEATURE=camera
[[ $(feat camera off) == off ]] && skip "camera" "off for this VM (chosen at setup)"
# The microphone: the VM's app records only with macOS's permission, and its
# recording helper cannot ask (docs/troubleshooting.md, finding 22). Its log says so.
FEATURE=""; miclog=""
d=$(app_dir "$VM" 2>/dev/null) && miclog="$d/logs/qemu.log"; micapp="OmacVM"
if [[ -n $miclog && -f $miclog ]]; then
  if grep -q -e "Failed to start input audio queue" -e "SDL_OpenAudioDevice for recording failed" -e "no microphone permission yet" "$miclog"; then
    bad "microphone" "macOS does not let $micapp record: System Settings > Privacy & Security > Microphone, then restart the VM" human
  # QEMU tries again while the VM records, so only its last word counts.
  elif mic=$(grep -e "the Mac's microphone did not start" -e "the Mac's microphone works again" "$miclog" | tail -1) && [[ $mic == *"did not start ("*")"* ]]; then
    mic=${mic#*did not start (}
    bad "microphone" "the Mac's microphone did not start (${mic%%)*}): allow $micapp in System Settings > Privacy & Security > Microphone, or choose another input under Sound" human
  else ok "microphone" "no refusal in $micapp's log"; fi
fi
# A VM app whose GPU context virglrenderer dropped draws nothing until it
# restarts; for the shell that is a black display without bar. QEMU's log
# (this run of the VM) names it: a GL context ("context error reported N
# "NAME""), or a Vulkan (Venus) one ("venus context N (NAME) is lost", from
# runtime 2.7.1; from 3.2.18 one the guest was closing says "ended while the
# guest closed it" instead and is not named here).
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  lost=$( { grep -o 'context error reported [0-9]* "[^"]*"' "$miclog" | sed 's/.*"\(.*\)"$/\1/'
            grep -o 'venus context [0-9]* ([^)]*) is lost' "$miclog" | sed 's/^venus context [0-9]* (\(.*\)) is lost$/\1 (Vulkan)/'
          } | grep -v '^$' | sort -u | paste -sd, - | sed 's/,/, /g')
  # Not a failure by itself: the app may have been restarted since (the VM's
  # "desktop" line says whether the shell draws now).
  # The app restarts the desktop (and the shell) by itself (DesktopRecovery).
  restarts=$(grep -ac "restarting the VM's desktop by itself" "$miclog")
  again=""
  (( restarts > 0 )) && again="; the app restarted the desktop by itself $restarts time(s), closing the apps open in it"
  if [[ -n $lost ]]; then
    skip "GPU contexts" "lost earlier in this run by: $lost$again (an app that draws nothing needs a restart; the shell: omarchy-restart-shell)"
  else ok "GPU contexts" "no VM app lost its GPU context in this run"; fi
  # The VM's graphics memory on the Mac (on top of its VM memory): now and
  # the peak of this run from QEMU's status file (logs/gpu-memory, written
  # while the VM runs), else the peak QEMU's log has (512 MB steps). Refused
  # only past the runaway budget or when macOS itself was short of memory.
  FEATURE=gpu-memory   # the control centre's Graphics memory row (only there)
  gm="$(dirname "$miclog")/gpu-memory"
  gmv() { sed -n "s/^$1=//p" "$gm" 2>/dev/null | head -1; }
  gb() { awk -v m="$1" 'BEGIN { printf (m < 1024 ? "%d MB" : "%.1f GB"), (m < 1024 ? m : m / 1024) }'; }
  budget=$(grep -o 'guest GPU memory budget: [0-9]* MB' "$miclog" | tail -1 | grep -o '[0-9]*')
  if [[ -s $gm && -n $(gmv in_use_mb) ]]; then
    use=$(gmv in_use_mb) peak=$(gmv peak_mb) refused=$(gmv refused) pressure=$(gmv pressure)
    what="$(gb "$use") now (peak $(gb "$peak")), from the Mac on top of the VM memory; macOS memory pressure $pressure"
    # 3.0.5: the guard's last part is the desktop's (virgl-gpu-guard-desktop-reserve.patch).
    reserve=$(gmv reserve_mb)
    [[ ${reserve:-0} != 0 ]] && what="$what; apps up to $(gb "$(gmv apps_mb)"), the last $(gb "$reserve") kept for the desktop"
    if (( ${refused:-0} > 0 )); then
      bad "graphics memory" "$what; $refused allocation(s) refused this run ($(grep -o -e 'budget of [0-9]* MB reached' -e "apps' share of [0-9]* MB reached" -e 'macOS is short of memory' -e "past the apps' share" "$miclog" | sort -u | paste -sd, - | sed 's/,/, /g')): an app may have lost its GPU context"
    else ok "graphics memory" "$what"; fi
  elif [[ -n $budget ]]; then
    peak=$(grep -o 'guest GPU memory in use: [0-9]* MB' "$miclog" | tail -1 | grep -o '[0-9]*')
    if grep -q -e 'guest GPU memory budget of [0-9]* MB reached' -e "apps' share of [0-9]* MB reached" -e 'macOS is short of memory' "$miclog"; then
      bad "graphics memory" "refused this run (budget $budget MB or macOS short of memory): an app may have lost its GPU context (restart the VM)"
    else ok "graphics memory" "${peak:+peak about $(gb "$peak"), }no fixed limit (runaway guard $(gb "$budget"))"; fi
  fi
  FEATURE=""
  # The VM's memory, and the VM's file cache this run: OmacVM.app asks the VM
  # to drop its file cache when macOS warns, and for its cold file cache while
  # macOS compresses the VM or when the VM is quiet only with a QEMU that gives
  # the pages back to macOS (qemu.log's "give-back while macOS compresses:
  # on|off" line; logs/memory-giveback, ADR 0059), until that QEMU finds macOS
  # keeping them anyway (kept=1, ADR 0062). The idle give-backs have their own
  # count (idle=, idle_mb=), not in "N times". The numbers are what the VM
  # freed and QEMU's footprint, not what the Mac got back. Never a failure: a
  # hint when macOS holds much compressed and the VM had little left to give.
  vmm=$(app_env "$(dirname "$(dirname "$miclog")")" MEM_MB); [[ $vmm =~ ^[0-9]+$ ]] || vmm=""
  mg="$(dirname "$miclog")/memory-giveback"
  mgv() { sed -n "s/^$1=//p" "$mg" 2>/dev/null | head -1; }
  what="${vmm:+$(gb "$vmm")}"
  # The app's own line: the first one (the app writes it within a second of the start, before the VM
  # boots; later QEMU lines can carry text from the VM). The words are check's.
  case $(LC_ALL=C grep -a -o -E 'OmacVM: VM memory: give-back while macOS compresses: (on|off)' "$miclog" 2>/dev/null | head -1) in
    *": on") if [[ $(mgv kept) == 1 ]]; then
               what="${what:+$what; }give-back while macOS compresses: off for the rest of this run (macOS kept the pages QEMU gave back)"
             else what="${what:+$what; }give-back while macOS compresses: on"; fi ;;
    *": off") what="${what:+$what; }give-back while macOS compresses: off (this QEMU keeps given-back pages)" ;;
  esac
  # What the VM said it freed (given_mb); for the warning's drop, which says
  # nothing, how much QEMU's footprint fell in the minute after.
  mgn=$(mgv count) mgb=$(mgv given_mb) mga=$(mgv at) mgw=$(mgv trigger) mgf=0
  [[ $mgb =~ ^[0-9]+$ ]] || { mgb=$(mgv returned_mb); mgf=1; }
  if [[ $(mgv off) == 1 ]]; then
    what="${what:+$what; }its balloon does not report free pages: what it frees stays on the Mac this run"
  elif [[ $mgn =~ ^[1-9][0-9]*$ && $mgb =~ ^[0-9]+$ && $mga =~ ^[0-9]+$ ]]; then
    case $mgw in
      compressing) mgw="macOS was compressing the VM" ;;
      warning|critical) mgw="macOS was short of memory" ;;
      *) mgw="" ;;
    esac
    # How many this run, and what the last one freed (not that many times as much).
    if [[ $mgn == 1 ]]; then mgl="the VM freed file cache once this run, at"; else mgl="the VM freed file cache $mgn times this run, the last at"; fi
    if (( mgf && mgb == 0 )); then mgr="QEMU's footprint no smaller a minute later"
    elif (( mgf )); then mgr="QEMU's footprint $(gb "$mgb") smaller a minute later"; else mgr="$(gb "$mgb")"; fi
    what="${what:+$what; }$mgl $(date -r "$mga" +%H:%M)${mgw:+ ($mgw)}: $mgr"
    pgsz=$(sysctl -n hw.pagesize 2>/dev/null) ram=$(sysctl -n hw.memsize 2>/dev/null)
    stored=$(vm_stat 2>/dev/null | awk -F: '$1 == "Pages stored in compressor" { gsub(/[ .]/, "", $2); print $2 }')
    if (( mgb < 256 )) && [[ $stored =~ ^[0-9]+$ && $pgsz =~ ^[0-9]+$ && $ram =~ ^[0-9]+$ ]] && (( stored * pgsz >= ram / 4 )); then
      what="$what; macOS holds $(gb $(( stored * pgsz / 1048576 ))) compressed and the VM had little left to give: a smaller VM memory leaves the Mac more (omacvm resources)"
    fi
  elif [[ ! $(mgv idle)$(mgv cold) =~ [1-9] ]]; then
    what="${what:+$what; }the VM freed no file cache this run"
  fi
  # The idle give-backs (cache and compacted free memory, by the VM's own count).
  mgi=$(mgv idle) mgim=$(mgv idle_mb)
  if [[ $(mgv off) != 1 && $mgi =~ ^[1-9][0-9]*$ && $mgim =~ ^[0-9]+$ ]]; then
    if [[ $mgi == 1 ]]; then mgi="once"; else mgi="$mgi times"; fi
    what="${what:+$what; }while the VM was idle it gave back memory $mgi this run, $(gb "$mgim") by its own count"
  fi
  # The memory-optimized kernel instead lets go of its unused files every 5 minutes (giveback.sh cold).
  mgc=$(mgv cold) mgcm=$(mgv cold_mb) mgca=$(mgv cold_at)
  if [[ $(mgv off) != 1 && $mgc =~ ^[1-9][0-9]*$ && $mgcm =~ ^[0-9]+$ && $mgca =~ ^[0-9]+$ ]]; then
    case $(mgv cold_act) in
      cold) mgw="every 5 minutes the VM gives back files it no longer uses and scattered free memory" ;;
      nogens) mgw="the VM keeps files it no longer uses (its kernel does not show their age as expected) and gives back only scattered free memory" ;;
      *) mgw="the VM's last look for files it no longer uses did not finish" ;;
    esac
    what="${what:+$what; }$mgw: $(gb "$mgcm") this run, last at $(date -r "$mgca" +%H:%M)"
  fi
  [[ -n $what ]] && ok "VM memory" "$what"
  # Activity Monitor's Memory for the VM (QEMU's footprint) and what it is made
  # of, without a guess: the VM's memory this run (QEMU's -m; "at most": Linux
  # may not have touched all of it, and what it gave back has left), its
  # graphics now as the VM counts them (logs/gpu-memory), and the rest: QEMU
  # itself, the graphics' overhead on the Mac and the VM's pages QEMU's own
  # threads touched, which macOS counts a second time, compressed or not (ADR
  # 0066). A QEMU that sweeps its own view of the VM's RAM (its first
  # "own-view sweep: on" line in qemu.log, from 3.2.17) drops that count every
  # few minutes: then only what it touched since its last sweep. A sweep that
  # is off ("own-view sweep: off (why)", from 3.2.18 also when its trial on
  # scratch memory failed) or stopped for the run ("stopped for this run:
  # why") gives the plain words and its why (printable ASCII, 120 characters
  # at most). The words come from this QEMU's lines, not from this omacvm's
  # version (an omacvm can run beside an older app; 3.2.16's QEMU has no
  # line, and then no why). Only while QEMU runs and writes
  # logs/gpu-memory. Memory above this Mac's Best tier is a warning (the same
  # words as omacvm resources), never a failure; the setting stays.
  am_pid=$(app_pid_dir "$(dirname "$(dirname "$miclog")")")
  am_gpu=$(gmv in_use_mb)
  if [[ $am_pid =~ ^[0-9]+$ && -s $gm && ! -L $gm && $am_gpu =~ ^[0-9]{1,7}$ ]] && am_fp=$(fp_mb "$am_pid") && [[ $am_fp =~ ^[0-9]{1,8}$ ]]; then
    am_vm=$(ps -o args= -p "$am_pid" 2>/dev/null | LC_ALL=C grep -a -o -E ' -m [0-9]{1,8}M( |$)' | head -1 | LC_ALL=C tr -cd '0-9')
    [[ $am_vm =~ ^[0-9]{1,8}$ ]] || am_vm=$vmm
    if [[ $am_vm =~ ^[0-9]{1,8}$ ]]; then
      what="$(gb "$am_fp") for the VM: VM memory at most $(gb "$am_vm"), graphics $(gb "$am_gpu") now"
      am_rest=$(( am_fp - am_vm - am_gpu ))
      am_twice="pages of the VM QEMU touched, which macOS counts twice"
      am_start=$(LC_ALL=C grep -a -m1 -E 'OmacVM: own-view sweep: (on|off)' "$miclog" 2>/dev/null)
      am_stop=$(LC_ALL=C grep -a -m1 'OmacVM: own-view sweep: stopped for this run: ' "$miclog" 2>/dev/null)
      am_off=""
      if [[ $am_start == *"OmacVM: own-view sweep: on"* && -z $am_stop ]]; then
        am_twice="pages of the VM QEMU touched since its last sweep, counted twice until then"
      elif [[ $am_start == *"OmacVM: own-view sweep: on"* ]]; then
        am_off=$(printf '%s\n' "$am_stop" | LC_ALL=C sed -E -n \
          's/.*OmacVM: own-view sweep: stopped for this run: (.*); Activity Monitor counts .*/\1/p')
      elif [[ $am_start == *"OmacVM: own-view sweep: off ("* ]]; then
        am_off=$(printf '%s\n' "$am_start" | LC_ALL=C sed -E -n \
          -e 's/.*OmacVM: own-view sweep: off \((.*)\): Activity Monitor counts .*/\1/p' \
          -e 's/.*OmacVM: own-view sweep: off \((.*)\)$/\1/p')
      fi
      am_off=$(printf '%s' "$am_off" | LC_ALL=C tr -cd '\040-\176')
      (( ${#am_off} > 120 )) && am_off="${am_off:0:117}..."
      (( am_rest > 0 )) && what="$what, the rest $(gb "$am_rest") (QEMU itself, graphics overhead and $am_twice)"
      [[ -n $am_off ]] && what="$what; QEMU's own-view sweep is off for this run: $am_off"
      mac_specs
      am_warn=$(mem_warning app "$am_vm" "$VM")
      # A memory set while the VM runs (vm.env, e.g. lowered to Best) is not in
      # effect yet: say so, or the warning reads as if nothing was done.
      if [[ -n $am_warn && $vmm =~ ^[0-9]{1,8}$ && $vmm != "$am_vm" ]]; then
        if (( vmm % 1024 )); then am_warn="$am_warn; $vmm MB is set (applies at the next start)"
        else am_warn="$am_warn; $(( vmm / 1024 )) GB is set (applies at the next start)"; fi
      fi
      if [[ -n $am_warn ]]; then warn "Activity Monitor" "$what; $am_warn"
      else ok "Activity Monitor" "$what"; fi
    fi
  fi   # Activity Monitor
  # When the VM stood still this run (logs/vm-stalls, QEMU's stall note, ADR
  # 0060): its vCPUs blocked in macOS's kernel waiting for memory (the Mac
  # paged then), blocked there while the Mac did not page, or waiting for a
  # Mac core; QEMU's main loop with the BQL (the VM waited); QEMU's graphics
  # thread in a call to the Mac. Stalls of the main loop of 0.3 s to 2 s
  # (short_*) are ordinary now and then, so ok only names them; 6 or more in
  # ten minutes is a VM that hangs again and again (#912). A warning, never a
  # failure. Short stalls of a vCPU can be missed (ADR 0060), so ok says only
  # that none was seen. A runtime without the note writes no file: no line.
  vs="$(dirname "$miclog")/vm-stalls"
  if [[ -f $vs && ! -L $vs ]]; then
    vsv() { v=$(sed -n "s/^$1=//p" "$vs" 2>/dev/null | head -1); [[ $v =~ ^[0-9]{1,12}$ ]] && echo "$v" || echo 0; }
    vsw() { sed -n "s/^$1=//p" "$vs" | head -1 | LC_ALL=C tr -cd 'A-Za-z0-9_ .,:()+-' | cut -c1-100; }
    secs() { awk -v m="$1" 'BEGIN { printf (m < 10000 ? "%.1f s" : "%d s"), m / 1000 }'; }
    n=$(vsv stalls) longest=$(vsv longest_ms) gn=$(vsv gpu_stalls) gl=$(vsv gpu_longest_ms)
    mn=$(vsv main_stalls) ml=$(vsv main_longest_ms)
    cause=$(sed -n 's/^longest_cause=//p' "$vs" | head -1)
    sn=$(vsv short_stalls) sl=$(vsv short_longest_ms) sm=$(vsv short_most_10min)
    where=$(vsw gpu_last_where) mwhere=$(vsw main_last_where) swhere=$(vsw short_last_where)
    more=""
    (( sm >= 6 )) && more="QEMU's main loop held the VM for a moment $sn time(s), up to $sm in ten minutes (longest $(secs "$sl")${swhere:+, last seen in $swhere})"
    (( mn > 0 )) && more="QEMU's main loop held the VM $mn time(s) (longest $(secs "$ml")${mwhere:+, in $mwhere})${more:+; $more}"
    (( gn > 0 )) && more="${more:+$more; }QEMU's graphics thread stood still $gn time(s) (longest $(secs "$gl")${where:+, in $where})"
    if (( n > 0 )) && [[ $cause == cpu ]]; then
      warn "VM stalls" "waited for the Mac's CPUs $n time(s) this run (longest $(secs "$longest"))${more:+; $more}"
    elif (( n > 0 )) && [[ $cause == kernel ]]; then
      warn "VM stalls" "stood still $n time(s) this run (longest $(secs "$longest")), blocked in macOS's kernel while the Mac was not paging (logs/qemu.log has each)${more:+; $more}"
    elif (( n > 0 )); then
      mac=$(sysctl -n hw.memsize 2>/dev/null); mac=${mac:+$(( mac / 1073741824 )) GB}
      warn "VM stalls" "stood still $n time(s) this run (longest $(secs "$longest")): the Mac ran out of memory (${vmm:+VM memory $(gb "$vmm"), }${peak:+graphics peak $(gb "$peak"), }Mac ${mac:-?}); give the VM less: omacvm resources --vm \"$VM\"${more:+; $more}"
    elif [[ -n $more ]]; then
      warn "VM stalls" "$more"
    elif (( sn > 0 )); then
      ok "VM stalls" "no long stall seen this run; QEMU's main loop held the VM for a moment $sn time(s) (longest $(secs "$sl"))"
    else ok "VM stalls" "no stall seen this run"; fi
  fi
fi
# The GPU path an app VM took this run (qemu.log starts fresh with each run):
# fences from the sync thread or polled, frames as IOSurfaces or with a
# CAOpenGLLayer. GPU safe mode takes the old path on purpose; without it the
# old path is a fallback (still works, slower), and qemu.log says why.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  fences=$(grep -o 'virgl fences .*' "$miclog" | tail -1)
  frames=$(grep -o 'GL frames shown .*' "$miclog" | tail -1)
  if [[ -n $fences$frames ]]; then
    g="fences ${fences#virgl fences }, frames ${frames#GL frames shown }"
    if [[ $fences == *"did not start"* ]] || grep -q 'IOSurface present failed' "$miclog"; then
      bad "GPU path" "$g: a fallback (logs/qemu.log says why)"
    elif [[ $(defaults read org.omacvm.app gpuSafeMode 2>/dev/null) == 1 ]]; then
      ok "GPU path" "$g (GPU safe mode)"
    else ok "GPU path" "$g"; fi
  fi
fi
# The window's surfaces this run (#562): the present makes them lossless-compressed
# where that was checked on screen (8-bit since 3.2.1, #531; half float with HDR or
# Extra brightness since 3.2.6, #536), else plain; qemu.log names the kind at the
# first frame and when it changes (the last line of each kind counts). Plain looks
# the same and costs more GPU work; a failure makes them plain for the rest of the run.
surfaces_line() {   # qemu.log -> "ok|warn<TAB>detail", nothing without a surface line
  local s8 sh off failed d=""
  s8=$(grep -oE 'cocoa: 8-bit surfaces (lossless-compressed|plain)' "$1" | tail -1)
  sh=$(grep -oE 'cocoa: half-float surfaces (lossless-compressed|plain)' "$1" | tail -1)
  [[ -n $s8$sh ]] || return 0
  off=$(grep -oE 'cocoa: lossless surfaces: off \(.*\)' "$1" | tail -1)
  failed=$(grep -oE 'cocoa: lossless (half-float )?surfaces failed' "$1" | tail -1)
  [[ -n $s8 ]] && d="8-bit ${s8##* }"
  [[ -n $sh ]] && d="${d:+$d, }half float ${sh##* }"
  [[ -n $off ]] && d="$d; lossless off ${off#cocoa: lossless surfaces: off }"
  if [[ -n $failed ]]; then
    printf 'warn\t%s\n' "$d; ${failed#cocoa: } this run, plain from then on: the window looks the same, with more GPU work (logs/qemu.log says when)"
  else
    printf 'ok\t%s\n' "$d"
  fi
}
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  sl=$(surfaces_line "$miclog")
  case ${sl%%$'\t'*} in
    ok) ok "window surfaces" "${sl#*$'\t'}" ;;
    warn) warn "window surfaces" "${sl#*$'\t'}" ;;
  esac
fi
# Copy only what changed (partial present, ADR 0051) this run: the app's word at the
# start ("OmacVM: partial present: on|off (why)") and QEMU's count once a minute while
# frames come (frames drawn in part, in full and why; the last count). Whole frames are
# no fault: a desktop on the stock driver of Linux 7.3 or older sends whole frames. A
# check mode (tests) that found differing pixels warns. Nothing from an app before it.
partial_line() {   # qemu.log -> "ok|warn<TAB>detail", nothing without the app's line
  local l why c bad
  l=$(sed -n 's/^OmacVM: partial present: //p' "$1" | tail -1)
  [[ -n $l ]] || return 0
  why=$(sed -n 's/^o[nf]* (\(.*\))$/\1/p' <<<"$l")
  if [[ $l != on* ]]; then printf 'ok\t%s\n' "off (${why:-no reason given})"; return 0; fi
  c=$(grep -oE 'cocoa: partial present, last [0-9]+ s: .*' "$1" | tail -1)
  bad=$(grep -oE 'cocoa: present check, so far: [0-9]+ of [0-9]+ checks bad' "$1" | tail -1)
  if [[ -n $bad && ${bad#cocoa: present check, so far: } != 0\ of* ]]; then
    printf 'warn\t%s\n' "on, but its check mode found differing pixels: ${bad#cocoa: present check, so far: } (logs/qemu.log has each)"
  elif [[ -n $c ]]; then
    printf 'ok\t%s\n' "on: ${c#cocoa: partial present, }"
  else
    printf 'ok\t%s\n' "on (${why}); QEMU counts the frames once a minute while they come"
  fi
}
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  pl=$(partial_line "$miclog")
  case ${pl%%$'\t'*} in
    ok) ok "Copy only what changed" "${pl#*$'\t'}" ;;
    warn) warn "Copy only what changed" "${pl#*$'\t'}" ;;
  esac
fi
# Whether the VM's GPU work ran without QEMU's big lock this run (ADR 0046,
# gpuOffMainLoop: on by default after 3.1.25). A runtime before 3.1.18 says nothing.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  case $(grep -o 'virgl runs with[a-z ]* the BQL.*' "$miclog" | tail -1) in
    "virgl runs without the BQL"*) ok "GPU lock" "virgl's GPU-only commands run without QEMU's big lock (gpuOffMainLoop)" ;;
    *"fences polled"*) warn "GPU lock" "gpuOffMainLoop is on, but fences are polled this run: virgl keeps QEMU's big lock" ;;
    "virgl runs with the BQL"*) ok "GPU lock" "virgl runs with QEMU's big lock (Graphics without QEMU's lock is off)" ;;
  esac
fi
# VM CPU clock saver this run (ADR 0073, vcpuClockSaver: experimental, off by
# default). QEMU's last line says what the vCPUs did with the switch (it can
# change while the VM runs); nothing when it is off or the runtime is older.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  vcs=$(grep -o 'OmacVM: vCPU clock saver: .*' "$miclog" | tail -1); vcs=${vcs#OmacVM: vCPU clock saver: }
  if [[ $vcs =~ ^on,\ ([0-9]+)\ of\ ([0-9]+)\ vCPUs ]]; then
    if [[ ${BASH_REMATCH[1]} == "${BASH_REMATCH[2]}" && ${BASH_REMATCH[1]} != 0 ]]; then
      ok "VM CPU clock saver" "on: the VM's CPUs run at the clock of their own work (experimental)"
    else
      warn "VM CPU clock saver" "on, but only ${BASH_REMATCH[1]} of ${BASH_REMATCH[2]} VM CPUs joined: the others run as before"
    fi
  elif [[ $vcs == "not available: "* ]]; then
    vcs=${vcs#not available: }
    warn "VM CPU clock saver" "on, but not available (${vcs% (*}): the VM's CPUs run as before"
  fi
fi
# Vulkan windows without a copy this run (ADR 0047, vkWindowsNoCopy: on by default
# after 3.1.25). virglrenderer says so once Venus made its device; nothing when
# the switch is off. MoltenVK (macOS 15) always copies: that is no warning.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  case $(grep -o 'Vulkan windows are [a-zA-Z]*.*' "$miclog" | tail -1) in
    "Vulkan windows are IOSurfaces"*) ok "Vulkan windows" "without a copy (IOSurfaces; vkWindowsNoCopy)" ;;
    *"driver is not KosmicKrisp"*) ok "Vulkan windows" "copied (the Vulkan driver is MoltenVK)" ;;
    "Vulkan windows are copied"*) warn "Vulkan windows" "vkWindowsNoCopy is on, but they are copied this run: $(grep -o 'no IOSurfaces: [^)]*' "$miclog" | tail -1)" ;;
  esac
fi
# HDR and 10-bit colour this run (experimental: the app's hdr switch). The app
# says "on (...)" or, with the switch on, "off (why)"; nothing when it is off.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  hdrline=$(sed -n 's/^OmacVM: HDR: //p' "$miclog" | tail -1)
  hdrwhy=$(printf '%s\n' "$hdrline" | sed -n 's/^o[nf]* (\(.*\))$/\1/p')
  case $hdrline in
    "on "*) ok "HDR" "$hdrwhy (experimental)" ;;
    "off "*) warn "HDR" "HDR is on, but this start got none: $hdrwhy" ;;
  esac
fi
# Extra brightness (experimental: the app's extraBrightness switch, ADR 0050).
# QEMU follows the switch while the VM runs and says what it does now (its
# last line wins); else the app's line from the start. Nothing when it is off.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  xb=$(grep -o 'cocoa: extra brightness: .*' "$miclog" | grep -v 'display from OMACVM_TEST_EDR' | tail -1)
  xb=${xb#cocoa: extra brightness: }
  [[ -n $xb ]] || xb=$(sed -n 's/^OmacVM: extra brightness: \(off (.*)\)$/\1/p' "$miclog" | grep -v '^off (switch off)$' | tail -1)
  # ", over HDR": it wins over the VM's HDR while it is on (3.1.30); an older app said "not with HDR yet".
  xbover=
  if [[ $xb == *", over HDR" ]]; then
    xb=${xb%, over HDR}
    xbover=", over HDR: no HDR highlights while it is on"
  fi
  case $xb in
    "on, "*) ok "Extra brightness" "on (${xb#on, } now$xbover, experimental)" ;;
    "held back by macOS, "*) ok "Extra brightness" "on, held back by macOS to ${xb#held back by macOS, } now (the Mac is warm or the panel is bright$xbover)" ;;
    "not on this display"*) skip "Extra brightness" "the VM window's display has no extra brightness ${xb#not on this display }" ;;
    "not with HDR yet"*) skip "Extra brightness" "off while the VM shows HDR (OmacVM.app before 3.1.30)" ;;
    "off (switch off)"|"") ;;
    "off ("*) warn "Extra brightness" "extra brightness is on, but this run has none ${xb#off }" ;;
  esac
fi
# OmacVM.app's Graphics setting: what this start got (the app says so in
# qemu.log), and whether the next start gets something else.
if [[ $TYPE == app ]] && gd=$(app_dir "$VM" 2>/dev/null); then
  FEATURE=graphics
  gl=$(sed -n 's/^OmacVM: graphics: //p' "$gd/logs/qemu.log" 2>/dev/null | tail -1)
  gc=$(graphics_choice "$gd"); gn=$(graphics_next_start "$gd"); gs=$(graphics_summary "$gd")
  if [[ -z $gl ]]; then
    skip "Graphics" "$(graphics_title "$gc"): $gs from the VM's next start (an app from before 3.0.0 has OpenGL only)"
  elif gf=$(graphics_fallback "$gd") && [[ $(graphics_wants "$gd") == vulkan ]]; then
    # Vulkan fell back and stays off until chosen again (graphics-fallback).
    # Choosing the same setting again clears it (graphics.sh), whatever it is.
    warn "Graphics" "$GRAPHICS_DID_NOT_START ($gf; choose the setting again to try Vulkan once more: omacvm graphics --vm \"$VM\" $gc)"
  elif [[ $gl == *"(${GRAPHICS_DID_NOT_START%%:*}"* ]]; then
    # Vulkan fell back for this start only; the next start tries it again.
    warn "Graphics" "this start: $gl"
  elif [[ ${gl%% *} != "$gc" || $gl != *"-> $gn "* ]]; then
    skip "Graphics" "this start: $gl; $(graphics_title "$gc") gives $gs from the VM's next start"
  elif graphics_waiting_for_driver "$gd"; then
    [[ $gc == auto ]] && gs="OpenGL until the VM has its Vulkan driver"
    skip "Graphics" "$(graphics_title "$gc"): $gs (omacvm apply, or omacvm graphics --vm \"$VM\" $gc while it runs)"
  else ok "Graphics" "$(graphics_title "$gc"): $gl"; fi
  FEATURE=""
fi
# Vulkan in an app VM (Graphics Vulkan): the Mac driver QEMU picked
# this run (qemu.log starts fresh with each run). KosmicKrisp falls back to
# MoltenVK when it cannot run.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  FEATURE=graphics
  v=$(grep -o 'vulkan driver: .*' "$miclog" | tail -1)
  case $v in
    "") ;;
    *kosmickrisp*) ok "Vulkan (Venus)" "KosmicKrisp" ;;
    *MoltenVK*)
      if grep -q 'unusable, trying MoltenVK' "$miclog"; then
        warn "Vulkan (Venus)" "MoltenVK: KosmicKrisp could not run on this Mac, Vulkan has fewer features (logs/qemu.log says why)"
      else ok "Vulkan (Venus)" "MoltenVK"; fi ;;
    *) ok "Vulkan (Venus)" "${v#vulkan driver: }" ;;
  esac
  FEATURE=""
fi
# macOS's own shortcuts while an app VM has the keyboard (this run): to the
# VM (switched off meanwhile), kept by the user's choice, or a fallback.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  if grep -q 'macOS shortcuts stay with macOS' "$miclog"; then
    skip "macOS shortcuts" "stay with macOS (the default; experimental, all to the VM: defaults write org.omacvm.app macShortcuts -bool false)"
  elif grep -q "macOS's switch for them was not found\|macOS shortcuts .*FAILED" "$miclog"; then
    warn "macOS shortcuts" "some stay with macOS: macOS refused to switch them off (logs/qemu.log)"
  elif grep -q 'macOS shortcuts off' "$miclog"; then
    ok "macOS shortcuts" "go to the VM while it has the keyboard (⌃⌥ Esc is macOS's)"
  fi
  # QEMU's keyboard tap (⌘ Tab, ⌘ Space, ⌘ ⇧ 4 to the VM) is an active tap:
  # OmacVM needs Accessibility ("control the computer"; Input Monitoring is
  # not enough); without it QEMU says so once at the start. An old
  # "control the computer" entry (an earlier build's signature) refuses
  # whatever the Accessibility switch shows.
  if grep -q 'Could not create event tap' "$miclog"; then
    warn "VM keyboard" "macOS refused OmacVM's key tap: ⌘ Tab, ⌘ Space, ⌘ ⇧ 4 can go to macOS. Allow… in OmacVM.app's window (it clears what macOS kept for an older build: OmacVM can show as on under Accessibility and still not count), or: tccutil reset PostEvent org.omacvm.app, then System Settings › Privacy & Security › Accessibility: OmacVM on; restart the VM"
  fi
fi
# The globe key on its own (3.0.1): to the VM while it has the keyboard.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  if grep -q 'globe key stays with macOS' "$miclog"; then
    skip "globe key" "stays with macOS (defaults write org.omacvm.app globeKeyToVM -bool false)"
  elif grep -q "globe key: macOS's switch for its shortcut was not found\|globe key .*FAILED" "$miclog"; then
    warn "globe key" "opens macOS's Emoji & Symbols: macOS refused to switch its shortcut off (logs/qemu.log)"
  elif grep -q 'globe key goes to the VM' "$miclog"; then
    ok "globe key" "goes to the VM while it has the keyboard (Omarchy's emoji picker)"
  fi
fi
# Sound on a busy Mac: the sound card's DMA and the mixer on their own
# real-time thread (3.1.16; audioMainLoop: in QEMU's main loop as before), the
# main loop at user-interactive QoS, and the sound card paced (no catch-up
# after a stall); the hidden audioClassic setting keeps QEMU's own timing.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  q=$(grep -o 'main loop QoS: .*' "$miclog" | tail -1)
  p=$(grep -o 'HDA sound pacing [a-z]*' "$miclog" | tail -1)
  sp=$(grep -o 'OmacVM: sound path: .*' "$miclog" | tail -1)
  pr=$(grep -o 'OmacVM: sound: own audio thread, [^,]*' "$miclog" | tail -1)
  pr=${pr#OmacVM: sound: own audio thread, }
  [[ $sp == *"own audio thread" ]] && q="own thread|$pr"
  case "$q|$p" in
    "own thread|default priority|"*) warn "sound timing" "macOS gave the sound's own thread no real-time priority: sound may crackle while the Mac is busy" ;;
    "own thread||"*) ok "sound timing" "sound card and mixer on their own real-time thread (no sound yet this start), sound card paced" ;;
    "own thread|"*) ok "sound timing" "sound card and mixer on their own real-time thread (${q#own thread|}), sound card paced" ;;
    "|") ;;   # a runtime before 3.0.0 says nothing
    *refused*) warn "sound timing" "macOS refused user-interactive QoS: sound may crackle while the Mac is busy" ;;
    *user-interactive"|HDA sound pacing on") ok "sound timing" "QEMU's main loop at user-interactive QoS, sound card paced" ;;
    *"|HDA sound pacing off") ok "sound timing" "QEMU's own sound timing (audioClassic)" ;;
    *) ok "sound timing" "${q:-main loop QoS: unknown}, ${p:-pacing unknown}" ;;
  esac
fi
# A Mac audio device that does not answer (coreaudiod stuck): QEMU opens it off
# its main loop and the VM runs without sound instead of hanging; qemu.log says
# so, and when the device works again.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  case $(grep -o "OmacVM: sound: the Mac's audio device [a-z ]*" "$miclog" | tail -1) in
    *"does not answer"*) warn "sound" "Mac audio device not answering, the VM runs without sound; fix: pick another output in System Settings > Sound, replug it, or sudo killall coreaudiod" ;;
    *"works again"*) ok "sound" "the Mac's audio device stopped answering earlier in this run and works again" ;;
  esac
fi
# Playback buffers the Mac's output takes (#548): AirPods refused the sound's
# own thread's 256-frame queue (AudioQueueStart -66681). QEMU opens wireless
# outputs with more, and tries a larger size when a start is refused.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  sb=$(grep -oE "OmacVM: sound: (playback buffers: .*|the Mac's output refused every buffer size up to [0-9]+ frames)" "$miclog" | tail -1)
  # A start with a wireless output already has the buffers a restart would give.
  wls=""; grep -q "OmacVM: sound: the Mac's output is wireless:" "$miclog" && wls=1
  case $sb in
    "") ;;   # an app from before 3.2.5, or no sound yet
    *"refused every buffer size"*) if [[ -n $wls ]]; then warn "sound buffers" "the Mac's output would not start at any buffer size (${sb##* up to }), the VM has no sound; this VM started with the wireless output's buffers, a restart does not change them; fix: pick another output in System Settings > Sound or connect this one again"; else warn "sound buffers" "the Mac's output would not start at any buffer size (${sb##* up to }), the VM has no sound; fix: pick another output in System Settings > Sound or connect this one again; with AirPods or another Bluetooth output, restart the VM while it is connected (the VM then opens it as QEMU's main loop path does)"; fi ;;
    *) ok "sound buffers" "${sb#OmacVM: sound: playback buffers: }" ;;
  esac
fi
# Disk flushes (3.2.1): each guest flush is a write barrier on the Mac's drive,
# so a power cut leaves the VM's file system whole; qemu.log says which call
# this start used (at the guest's first flush).
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  df=$(sed -n 's/^OmacVM: disk flush: //p' "$miclog" | tail -1)
  case $df in
    "") ;;   # an app from before 3.2.1, or no flush yet
    *"refused F_FULLFSYNC ("*"): barrier") ok "disk flush" "each flush is a write barrier on the Mac's drive (the drive refused F_FULLFSYNC)" ;;
    *"refused"*) warn "disk flush" "the drive the VM is on refused the write barrier: after a power cut the VM can lose recent writes (${df})" ;;
    "barrier"*) ok "disk flush" "each flush is a write barrier on the Mac's drive (F_BARRIERFSYNC)" ;;
    "full"*) ok "disk flush" "each flush waits for the Mac's drive (F_FULLFSYNC, OMACVM_DISK_FLUSH=full)" ;;
    "fsync"*) warn "disk flush" "no write barrier (OMACVM_DISK_FLUSH=fsync): after a power cut the VM's file system can be damaged" ;;
    *) ok "disk flush" "$df" ;;
  esac
fi
# The Mac folder (the app's setting, off by default): what this start shared,
# and whether the VM has it at ~/Mac.
if [[ $TYPE == app && -n $miclog && -f $miclog ]]; then
  mf=$(sed -n 's/^OmacVM: Mac folder: //p' "$miclog" | tail -1)
  case $mf in
    ""|off) ;;   # off, or an app from before the setting
    "off this start: "*) warn "Mac folder" "${mf#off this start: }" ;;
    *)
      if gssh "$IP" "mountpoint -q ~$U/Mac" < /dev/null 2>/dev/null; then ok "Mac folder" "$mf"
      else bad "Mac folder" "shared, but not at ~/Mac in the VM (omacvm apply installs omacvm-mac-folder; then restart the VM)"; fi ;;
  esac
fi
FEATURE=gestures
# With gestures off the VM's daemon is off too, so this VM needs no Gestures
# on the Mac.
if [[ $GESTURES == on ]]; then
  if running "$L_GESTURES"; then
    a=$(listeners "$GESTURES_PORT")
    IFS=$'\t' read -r gst gmiss <<<"$(gestures_state "$GESTURES_LOG")"
    if [[ " $a " == *" $HOST "* ]]; then ok "Gestures" "listening on $a"
    # Running, but waiting at start for a permission: it listens by itself once
    # that is granted (#330).
    elif [[ $gst == waiting ]]; then
      bad "Gestures" "running, but waiting for $gmiss permission (System Settings > Privacy & Security > $gmiss > OmacVM Gestures); it starts listening by itself once allowed" human
    else bad "Gestures" "not listening on $HOST (only: ${a:-nothing})"; fi
    keysonly=$(ps -o args= -p "$GESTURES_PID" 2>/dev/null | grep -c -- '--keys-only')
    if [[ $GESTURES == on && $keysonly != 0 ]]; then
      bad "trackpad gestures" "OmacVM Gestures runs keys-only on this Mac: src/mac/install.sh turns gestures back on"
    fi
    # A Mac mini, iMac or Studio may have no trackpad yet: the helper waits for one.
    if [[ $GESTURES == on && $keysonly == 0 ]]; then
      t=$(last_line "$GESTURES_LOG" 'no trackpad found|trackpad: ')
      case $t in
        "no trackpad"*) skip "trackpad" "none connected: the swipes start when a Magic Trackpad connects" ;;
        trackpad:*) ok "trackpad" "${t#trackpad: }" ;;
      esac
    fi
    if [[ $GESTURES == on && $GLIDE == on ]]; then
      FEATURE=scroll-momentum
      # OmacVM.app's VMs all connect from 127.0.0.1: this VM's own line first.
      g=$(grep "guest connected: ${IP%:*} " "$GESTURES_LOG" 2>/dev/null | grep -F "VM \"$VM\")" | tail -1)
      [[ -n $g ]] || g=$(grep "guest connected: ${IP%:*} " "$GESTURES_LOG" 2>/dev/null | tail -1)
      if [[ $g == *"scroll momentum on"* || $g == *"Glide on"* ]]; then ok "scroll momentum (Mac)" "on (trackpad only): a trackpad's scrolling goes to this VM in full screen, mice scroll one to one"
      elif [[ $(last_line "$GESTURES_LOG" 'omacvm-gestures: permissions: ') == *MISSING* ]]; then
        bad "scroll momentum (Mac)" "OmacVM Gestures waits for its Mac permissions (keyboard/trackpad access below); omacvm apply does not change them"
      else bad "scroll momentum (Mac)" "the helper does not scroll for this VM yet (omacvm apply --vm \"$VM\")"; fi
      FEATURE=gestures
    fi
    # The helper listens only once it has its permissions, so a later
    # "listening" line overrides a "waiting" one (e.g. a restart while waiting).
    # Gestures says which of its two permissions it has (at start and on each
    # change); one from before that: its older lines.
    p=$(last_line "$GESTURES_LOG" 'omacvm-gestures: permissions: ')
    if [[ -n $GESTURES_OLD ]]; then
      warn "keyboard/trackpad access" "not known: the running Gestures (pid $GESTURES_OLD, started by macOS, not its LaunchAgent) writes no log; omacvm update starts one that does"
    elif [[ $p == *MISSING* ]]; then
      miss=$(sed -E 's/^permissions: //; s/[A-Za-z ]+ granted(, )?//g; s/ MISSING//g; s/[, ]+$//' <<<"$p")
      # On in System Settings and still refused: an entry macOS kept for an
      # older build (#306). The helper clears its own once per build; by hand:
      bad "keyboard/trackpad access" "$miss off for OmacVM Gestures (the escape combo and gestures need it): System Settings > Privacy & Security. On there and still off: tccutil reset Accessibility $L_GESTURES; tccutil reset ListenEvent $L_GESTURES; launchctl kickstart -k gui/$(id -u)/$L_GESTURES, then allow it again" human
    elif [[ -n $p ]]; then ok "keyboard/trackpad access" "Accessibility + Input Monitoring"
    else
      p=$(last_line "$GESTURES_LOG" 'permission|listening on')
      [[ -z $p || $p == *granted* || $p == listening* ]] && ok "keyboard/trackpad access" "Accessibility + Input Monitoring" \
        || bad "keyboard/trackpad access" "${p}: System Settings > Privacy & Security" human
    fi
  else bad "Gestures" "OmacVM Gestures is not running ($HELPER_FIX)"; fi
else FEATURE=gestures; skip "Gestures" "trackpad gestures off (chosen at setup)"; fi
FEATURE=battery
# The Mac's battery: OmacVM.app passes it on its own port.
if [[ $(feat battery off) == on ]]; then
  pid=$(app_pid_dir "$(app_dir "$VM")" 2>/dev/null)
  if [[ -n $pid ]] && ps -o args= -p "$pid" | grep -q 'name=org.omacvm.battery'; then ok "battery (Mac)" "OmacVM.app passes it (virtio port)"
  else bad "battery (Mac)" "this OmacVM.app does not pass the battery: omacvm update, then shut the VM down and start it again"; fi
fi
[[ $(feat battery off) == off ]] && skip "battery (Mac)" "off for this VM (chosen at setup)"
FEATURE=""
# macOS's "Automatically hide and show the menu bar: Never" keeps the Mac's
# menu bar over the full-screen VM: a hint (it is the person's setting).
# OmacVM.app with "Keep the Dock and hot corners away" (the default) hides it
# in full screen anyway; without it, "Full screen including notch" falls back
# to normal full screen while macOS always shows it (#356).
MENU_HINT="System Settings > Menu Bar (older macOS: Control Center) > Automatically hide and show the menu bar: In Full Screen Only"
if [[ $(defaults read NSGlobalDomain AppleMenuBarVisibleInFullscreen 2>/dev/null) != 1 ]]; then
  ok "menu bar in full screen" "hidden by macOS"
elif [[ $TYPE == app ]] && notch_keep_dock_away; then
  ok "menu bar in full screen" "hidden by OmacVM.app (Keep the Dock and hot corners away), although macOS always shows it"
elif [[ $TYPE == app && $(notch_choice "$(app_dir "$VM" 2>/dev/null)") == fullpanel ]]; then
  FEATURE=""
  warn "menu bar in full screen" "macOS always shows it, so Full screen including notch starts as normal full screen: turn on Keep the Dock and hot corners away in OmacVM, or $MENU_HINT"
else
  skip "menu bar in full screen" "macOS always shows it: $MENU_HINT" human
fi
FEATURE=omanotch
# OmacVM.app's FullPanel start (src/lib/notch.sh): the VM draws the strip
# itself, so Omanotch has nothing to do for it.
fp_start=0
[[ $TYPE == app ]] && fp_dir=$(app_dir "$VM" 2>/dev/null) && notch_fullpanel_this_start "$fp_dir" && fp_start=1
if [[ $(feat omanotch off) == off ]]; then
  skip "Omanotch" "off for this VM (chosen at setup)"
elif (( fp_start )); then
  ok "Omanotch (Mac)" "not needed (full screen including notch): this start of the VM has no link to Omanotch"
elif pgrep -xq omanotch; then
  # Omanotch's own setting (defaults write ch.gillesgoetsch.omanotch flush -bool true|false).
  [[ $(defaults read ch.gillesgoetsch.omanotch flush 2>/dev/null) == 1 ]] && h="the notch's (flush)" || h="the menu bar's"
  ok "Omanotch (Mac)" "running, bar height: $h"
elif [[ ${notch:=$(mac_tool mac-notch 2>/dev/null || echo none)} != notch ]]; then skip "Omanotch (Mac)" "no notch on this Mac"
else skip "Omanotch (Mac)" "not running (omacvm update)"; fi
if [[ $TYPE == app && $(feat omanotch off) == on ]] && (( ! fp_start )); then
  rc=0; omanotch_serves_app || rc=$?
  (( rc != 1 )) || bad "Omanotch for OmacVM.app" "too old: it does not serve 127.0.0.1, so this VM's strip stays empty (omacvm update)"
  if (( rc == 0 )) && [[ $FAST_NET == on ]]; then
    rc=0; omanotch_serves_fast_network || rc=$?
    (( rc != 1 )) || bad "Omanotch for OmacVM.app" "too old for the fast network: it does not listen on 192.168.77.1, so this VM's strip stays empty (omacvm update)"
  fi
fi
# Touch ID (ADR 0041), the Mac's side: what a prompt needs here, one line
# that says what is missing (the VM's side: its own check).
FEATURE=touch-id
if [[ $(feat touch_id off) == on ]]; then
  tk=""; [[ -n ${VM:-} ]] && tk="$(vm_key_file "$TYPE" "$VM").touchid"
  tm=""
  if [[ -z $tk ]]; then tm="no VM name (--ip): the Mac keeps Touch ID keys by VM name (omacvm apply --vm NAME)"
  elif [[ ! -s $tk ]]; then tm="no Touch ID key for this VM on the Mac: omacvm apply --vm NAME makes it, or omacvm enable touch-id"
  elif ! running "$L_BRIDGE"; then tm="OmacVM Bridge is not running, and it asks the Mac's Touch ID: omacvm update"
  elif [[ $TYPE == app && ! -S $OMA_BRIDGE_SUPPORT/relay.sock ]]; then tm="OmacVM Bridge has no socket for OmacVM.app's requests: omacvm update"
  fi
  # The last request the Bridge logged for this VM (never what it was for).
  tl=$(grep -F "touchid: from " "$BRIDGE_LOG" 2>/dev/null | grep -F "(${VM:-?}): " | tail -1)
  [[ -z $tl ]] || tl="; last request ${tl:11:5}: ${tl##*): }"
  tn=$(bioutil -c 2>/dev/null | sed -n 's/.*:[[:space:]]*\([0-9][0-9]*\) biometric.*/\1/p' | head -1)
  tp=0; [[ $TYPE == app ]] && td=$(app_dir "$VM" 2>/dev/null) && { app_touchid_port "$td" || tp=$?; }
  if [[ -n $tm ]]; then bad "Touch ID (Mac)" "$tm"
  elif (( tp == 1 )); then
    # Started by OmacVM.app 3.0.3 or older, which added the port only with touch-id on at the start.
    skip "Touch ID (Mac)" "on from the VM's next start: shut it down, then start it again (OmacVM.app adds its Touch ID port at the start)" human
  elif [[ $tn == 0 ]]; then
    bad "Touch ID (Mac)" "no fingerprint in this Mac's Touch ID (or no sensor): System Settings › Touch ID & Password; until then the VM asks for the password, unless an Apple Watch approves for this Mac" human
  else ok "Touch ID (Mac)" "the VM's key, OmacVM Bridge$( [[ -n $tn ]] && echo " and $tn fingerprint(s)") ready$tl"; fi
fi
FEATURE=omanotch   # the Mac links row below, as before
# OmacVM.app: what of the Mac this start of the VM may use (the app reads
# the VM's features at start and says so in qemu.log). A feature that is off
# must get nothing; one switched on while the VM runs waits for its next start.
# The features app_links_stale reads, as the VM has them now (mac-ime and
# security-key off unless named).
links_features() {
  local k
  for k in omanotch gestures bridge battery camera; do printf '%s=%s ' "$k" "$(feat "$k" on)"; done
  printf 'mac-ime=%s security-key=%s' "$(feat mac_ime off)" "$(feat security_key off)"
}
if [[ $TYPE == app ]] && d=$(app_dir "$VM" 2>/dev/null); then
  l=$(sed -n 's/^OmacVM: Mac links: //p' "$d/logs/qemu.log" 2>/dev/null | tail -1)
  if [[ -z $l ]]; then
    skip "Mac links (app)" "this OmacVM.app serves every feature to every VM (older than 3.0.0: omacvm update)"
  else
    fs=$(links_features)
    open=$(app_links_stale "$d" "$fs" off) closed=$(app_links_stale "$d" "$fs" on)
    m=""
    [[ -z $open ]] || m="off for this VM, but the app still serves it: $open"
    [[ -z $closed ]] || m+="${m:+; }on, but closed to the VM since its start: $closed"
    # Touch ID is not one of these (its own "Touch ID (Mac)" row): the line's
    # "Touch ID off" is only how it was at the start, and it may be on now.
    lv=", $l, "; lv=${lv//, Touch ID port on, /, }; lv=${lv//, Touch ID on, /, }; lv=${lv//, Touch ID off, /, }
    lv=${lv#, }; lv=${lv%, }
    if [[ -n $m ]]; then bad "Mac links (app)" "$m (shut the VM down and start it again)"
    else ok "Mac links (app)" "$lv"; fi
  fi
fi
# OmacVM.app's USB devices (off by default, docs/usb.md): the switch at this
# start, the devices the VM has now (the app logs each connect and
# disconnect), and one the user wanted that macOS or a Mac app had. Per
# device the last line counts.
if [[ $TYPE == app ]] && d=$(app_dir "$VM" 2>/dev/null); then
  u=$(sed -n 's/^OmacVM: USB devices: //p' "$d/logs/qemu.log" 2>/dev/null | tail -1)
  usb_now=$(awk '
    /^OmacVM: USB: [0-9a-f][0-9a-f][0-9a-f][0-9a-f]:[0-9a-f][0-9a-f][0-9a-f][0-9a-f]/ {
      l = substr($0, 14)
      if (match(l, / connected \(/)) { k = substr(l, 1, RSTART - 1); s[k] = "on"; if (!(k in o)) { o[k] = ++n; ks[n] = k } }
      else if (match(l, / (disconnected|kept on the Mac|not connected)/)) {
        k = substr(l, 1, RSTART - 1); s[k] = (l ~ /not connected: in use on the Mac/) ? "busy" : "off"
        if (!(k in o)) { o[k] = ++n; ks[n] = k }
      }
    }
    END {
      for (i = 1; i <= n; i++) { k = ks[i]; if (s[k] == "on") on = on (on ? ", " : "") k; if (s[k] == "busy") b = b (b ? ", " : "") k }
      print on "|" b
    }' "$d/logs/qemu.log" 2>/dev/null)
  if [[ -n $u && $u != off ]]; then
    m="$u"
    [[ -n ${usb_now%%|*} ]] && m+="; with the VM now: ${usb_now%%|*}"
    if [[ -n ${usb_now#*|} ]]; then warn "USB devices (app)" "$m; a Mac app had ${usb_now#*|}: not connected (docs/usb.md)"
    else ok "USB devices (app)" "$m"; fi
  fi
fi
FEATURE=""
if [[ $TYPE == app ]]; then
  # OmacVM.app's full screen is macOS's own, in its own Space. Native: below
  # the notch, Omanotch fills the strip beside it. FullPanel (experimental,
  # src/lib/notch.sh): QEMU's window covers the strip and the VM's bar sits
  # there; QEMU logs "strip covered" once it has it, "strip lost" or "using
  # normal full screen" when it fell back, "display change: ..." while a
  # display change keeps the window below the notch (until "strip covered"),
  # "strip not back after a display change" when macOS kept it there after
  # the MacBook's display went and came back
  # (omacvm-cocoa-fullpanel-retake.patch; with "menu bar always shown" the
  # remedy is the menu bar setting, else leaving and entering full screen).
  # "strip taken again" is not read. A full screen on a display without a
  # camera housing (the lid closed, an external display) is skipped: it
  # takes the strip once it is on the MacBook's display (a start with the
  # lid closed too: omacvm-cocoa-fullpanel-late-arm.patch, #716).
  nd=$(app_dir "$VM" 2>/dev/null) || nd=""
  nmode=native; [[ -n $nd ]] && nmode=$(notch_choice "$nd")
  nlast=""; [[ -n $nd ]] && nlast=$(notch_this_start "$nd")
  if (( fp_start )); then
    nq=$(grep -E '^omacvm: full panel: (strip covered|strip lost|display change:|.*normal full screen)' "$nd/logs/qemu.log" 2>/dev/null | tail -1)
    nq=${nq#omacvm: full panel: }
    case $nq in
      "strip covered"*) ok "full screen (app)" "including notch (experimental): $nq; Omanotch idle" ;;
      "strip lost"*) warn "full screen (app)" "including notch set, but macOS moved the window below the notch: normal full screen until the next one ($nq)" ;;
      "display change:"*) warn "full screen (app)" "including notch set; a display change moved the window below the notch, the strip comes back once the displays settle and the Mac is unlocked ($nq)" ;;
      "strip not back after a display change (menu bar always shown)"*) warn "full screen (app)" "including notch set, but after a display change macOS shows its menu bar over the strip, so the window stays below the notch ($nq): $MENU_HINT, or turn on Keep the Dock and hot corners away in OmacVM (from the next start); then leave full screen and enter it again" ;;
      "strip not back"*) warn "full screen (app)" "including notch set, but after a display change macOS kept the window below the notch ($nq); leave full screen and enter it again to cover the strip" ;;
      "the full screen is on a display without a camera housing: normal full screen there"*) skip "full screen (app)" "including notch this start; the window is in full screen on a display without a notch now: it covers the strip again once it is on the MacBook's display" ;;
      "") skip "full screen (app)" "including notch this start, not in full screen on the MacBook's display yet" ;;
      *) warn "full screen (app)" "including notch set, but QEMU uses normal full screen: $nq" ;;
    esac
  elif [[ ${notch:=$(mac_tool mac-notch 2>/dev/null || echo none)} != notch && $nmode != fullpanel ]]; then skip "full screen (app)" "no notch on this Mac"
  elif [[ $nmode == fullpanel ]]; then
    full=0; notch_app_full_screen && full=1
    skip "full screen (app)" "including notch is set; this start: ${nlast:-not known}; next start: $(notch_next_start "$nd" "$(notch_mac_state)" "$full")"
  elif [[ $(feat omanotch off) == on ]]; then skip "full screen (app)" "notch via Omanotch: full screen in its own Space, Omanotch fills the strip"
  else skip "full screen (app)" "notch via Omanotch: full screen in its own Space; the strip stays black (Omanotch is off for this VM: omacvm enable omanotch)"; fi
fi
(( fails )) && mac_failed=1 || mac_failed=0
if (( MAC_ONLY )); then
  (( JSON )) && json_out "$( (( mac_failed )) && echo false || echo true)"
  (( ! mac_failed )); exit
fi

if (( JSON )); then
  out=$(gssh "$IP" "bash -s -- --user '$U' --tsv" < "$R/src/guest/check.sh"); guest=$?
  while IFS=$US read -r a b c d e; do
    if [[ $a == section ]]; then SECTION="VM: $b"
    elif [[ -n $a ]]; then ROWS+="$a$US$SECTION$US$b$US$c$US$d$US$e"$'\n'; fi
  done < <(tr '\t' '\037' <<<"$out")
  json_out "$( (( guest == 0 && ! mac_failed )) && echo true || echo false)"
  (( guest == 0 && ! mac_failed )); exit
fi
echo
echo "VM '$VM' at $IP"
gssh "$IP" "bash -s -- --user '$U'" < "$R/src/guest/check.sh"
guest=$?
(( mac_failed )) && echo "(and $fails check(s) failed on the Mac)"
(( guest == 0 && ! mac_failed ))
