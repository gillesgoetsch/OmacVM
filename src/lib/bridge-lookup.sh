# Does OmacVM Bridge itself find this VM? (sourced after mac.sh; macOS's bash
# 3.2; omacvm check's "Bridge finds this VM" line, #884.)
#
# For each request of a VM (the control centre, Graphics, Touch ID) the Bridge
# looks the VM up in a run of its own of `omacvm vms --json`, as a program of
# its own to macOS: what Terminal may read or reach, that run may not. So this
# asks the running Bridge, never the command from here: one request of the
# fixed list that changes nothing (GET /omacvm/updates), for that VM, on the
# Bridge's relay socket with the relay key, exactly as OmacVM.app passes on
# the VM's own (NativeControlBridge.swift). No VM can open that socket or has
# that key, and the Bridge answers nothing here that it did not answer
# before, so an older Bridge is asked the same way. Starts no VM.
#
#   bridge_lookup VM [BRIDGE_LOG]   prints STATUS<TAB>DETAIL, STATUS ok|warn|fail|skip
#     BRIDGE_LOG: what the running Bridge wrote (helper_log), for the reason
#     behind a refusal; "" when it is not known or not to be shown (its lines
#     can name other apps' files on the Mac: never in what a VM gets).

# Seconds a refusal is asked again: the Bridge looks again by itself 5 s after
# a VM it could not reach and 10 s after a run that failed. While it says it is
# looking (a run goes: the Bridge or the VM just started), longer.
BRIDGE_LOOKUP_AGAIN=${OMACVM_BRIDGE_LOOKUP_AGAIN:-12}
BRIDGE_LOOKUP_LOOKING=${OMACVM_BRIDGE_LOOKUP_LOOKING:-30}

# The answer for VM: its JSON, then a line with the HTTP status (000: none).
# The token and the key go in on stdin, never on a command line.
bridge_lookup_ask() {
  local s=$OMA_BRIDGE_SUPPORT
  printf 'Authorization: Bearer %s\nX-OmacVM-Relay: %s\nX-OmacVM-App-VM: %s\nX-OmacVM-Proto: 1\n' \
    "$(tr -d '[:space:]' < "$s/token")" "$(tr -d '[:space:]' < "$s/relay-key")" "$(printf %s "$1" | base64 | tr -d '\n')" |
    curl -s -m 15 --noproxy '*' --unix-socket "$s/relay.sock" -H @- -w '\n%{http_code}' http://localhost/omacvm/updates
}

# Why a run of the list by the Bridge gave none, from its own log: "TIME: REASON"
# (nothing when it says nothing of the last 10 minutes).
bridge_lookup_why() {   # BRIDGE_LOG
  local l t
  [[ -n ${1:-} ]] || return 0
  l=$(LC_ALL=C grep -aE 'control: omacvm vms --json.*(gave no list: |did not end within)' "$1" 2>/dev/null | tail -1)
  t=$(date -j -f '%Y-%m-%d %H:%M:%S' "${l:0:19}" +%s 2>/dev/null) || return 0
  (( $(date +%s) - t < 600 )) && printf '%s: %s' "${l:11:8}" "${l#*control: }"
  return 0
}

bridge_lookup() {
  local vm=$1 blog=${2:-} s=$OMA_BRIDGE_SUPPORT t0=$SECONDS a code body e why wait
  [[ -n $vm ]] || { printf 'skip\tno VM name (--ip): the Bridge finds a VM by its name\n'; return; }
  if [[ ! -S $s/relay.sock || ! -s $s/relay-key || ! -s $s/token ]]; then
    printf 'skip\tnot asked: this OmacVM Bridge has no socket for OmacVM.app'"'"'s requests (from before it, or just installed): omacvm update\n'; return
  fi
  # The key and the token only into this user's own folder (as connectSecure in the app).
  if [[ ! -O $s || ! -O $s/relay.sock || $(stat -f %Lp "$s") != 700 ]]; then
    printf 'warn\tnot asked: %s is not private to this Mac user (chmod 700)\n' "$s"; return
  fi
  while :; do
    a=$(bridge_lookup_ask "$vm"); code=${a##*$'\n'}; body=${a%$'\n'*}
    [[ $code == 409 && $(jq -r '.code // empty' <<<"$body" 2>/dev/null) == unknown-vm ]] || break
    wait=$BRIDGE_LOOKUP_AGAIN
    # Said in the text only (control.swift lookingText): "looking" comes with a wrong key alone.
    [[ $body == *"the Mac is looking at its VMs again"* ]] && wait=$BRIDGE_LOOKUP_LOOKING
    (( SECONDS - t0 < wait )) || break
    sleep 2
  done
  # Tabs and line ends would break the answer's fields.
  e=$(jq -r '.error // empty' <<<"$body" 2>/dev/null | tr '\t\n' '  ' | sed 's/ *$//')
  why=$(bridge_lookup_why "$blog" | tr '\t' ' ')
  case $code in
    200)
      if [[ -n $why ]]; then printf 'warn\tOmacVM Bridge answers this VM, but a look of its own at the VMs failed at %s\n' "$why"
      else printf 'ok\tOmacVM Bridge finds this VM by its own look at the VMs\n'; fi ;;
    404) printf 'skip\tnot asked: this OmacVM Bridge does not know the request (older than this omacvm): omacvm update\n' ;;
    409)
      case $(jq -r '.code // empty' <<<"$body" 2>/dev/null) in
        proto) printf 'skip\tnot asked: this OmacVM Bridge speaks another protocol: omacvm update\n' ;;
        *)
          [[ $e == *"cannot reach this VM"* ]] && e+=" (it looks again by itself within 2 minutes: omacvm check again then)"
          printf 'fail\tOmacVM Bridge refuses every request of this VM (control centre, Graphics, Touch ID): %s%s\n' "${e:-409}" "${why:+; its own look at the VMs failed at $why}" ;;
      esac ;;
    429) printf 'skip\tnot known: this VM has asked the Bridge too often in the last seconds (try again)\n' ;;
    401|403) printf 'fail\tOmacVM Bridge refuses OmacVM.app'"'"'s requests (%s): restart the Bridge, or omacvm update\n' "${e:-$code}" ;;
    000|"") printf 'fail\tOmacVM Bridge does not answer on its socket for OmacVM.app (relay.sock): omacvm update\n' ;;
    *) printf 'fail\tOmacVM Bridge refuses every request of this VM: %s\n' "${e:-HTTP $code}" ;;
  esac
}
