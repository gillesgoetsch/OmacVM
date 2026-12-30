#!/bin/bash
# omacvm check's "Bridge finds this VM" line (src/lib/bridge-lookup.sh, #884):
# what the Bridge itself gets when it looks the VM up, while this command
# finds the VM either way.
# 1. against the Bridge's own control centre code (control.swift, built with
#    bridge/mac/tests/lookup/main.swift) and a stand-in omacvm: the list, no
#    list (#884), a list without the VM, a VM it cannot reach, a slow run;
# 2. against made-up answers: older Bridges, refused keys, no answer;
# 3. check.sh's own lines: which feature, off, not running, and no Mac path in
#    what the Bridge passes on to the VM (--mac-only).
# No Bridge app, no VM, no port. The installed Bridge is not asked.
#   src/tests/bridge-lookup.sh
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d /tmp/omacvm-lookup.XXXXXX)   # short: a Unix socket's path has 103 bytes
PID=""
cleanup() { [[ -z $PID ]] || kill "$PID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
fails=0
expect() {   # WHAT WANT-PATTERN GOT
  # shellcheck disable=SC2053  # a pattern on purpose
  if [[ $3 == $2 ]]; then echo "ok   $1"; else echo "FAIL $1: want '$2', got '$3'"; fails=$((fails + 1)); fi
}
export HOME=$T/home CFFIXED_USER_HOME=$T/home
mkdir -p "$HOME" "$T/bin" "$T/mac/src/cmd" "$T/mac/src/lib"
source "$R/src/lib/mac.sh"
source "$R/src/lib/bridge-lookup.sh"
OMA_BRIDGE_SUPPORT=$T/support
mkdir -m 700 "$OMA_BRIDGE_SUPPORT"
openssl rand -hex 32 > "$OMA_BRIDGE_SUPPORT/token"; openssl rand -hex 32 > "$OMA_BRIDGE_SUPPORT/relay-key"
SOCK=$OMA_BRIDGE_SUPPORT/relay.sock
LOG=$T/bridge.log
stop_bridge() { [[ -z $PID ]] || { kill "$PID"; wait "$PID" 2>/dev/null; PID=""; }; rm -f "$SOCK"; }
up() { local i; for ((i = 0; i < 100; i++)); do [[ -S $SOCK ]] && return; sleep 0.1; done; echo "FAIL $1 did not start"; cat "$LOG"; exit 1; }

# ---- 1. the Bridge's own code ----
VM="Omar's VM ü"
printf '3.9.0\n' > "$T/mac/src/VERSION"; cp "$R/src/features.tsv" "$T/mac/src/"
cat > "$T/mac/omacvm" <<'SH'
#!/bin/bash
d=$(cd "$(dirname "$0")/.." && pwd)
[[ $* == "vms --json" ]] || { echo "asked for: $*" >> "$d/other"; exit 2; }
vm() { printf '{"omacvm": "3.9.0", "vms": [{"name": "%s", "type": "app", "state": "%s", "ip": "127.0.0.1:2222", "omacvm": "3.9.0", "reachable": %s, "setup": %s, "dir": "/x", "why": %s}]}\n' "$1" "$2" "$3" "$4" "$5"; }
case $(cat "$d/mode") in
  ok) vm "Omar's VM ü" running true true null ;;
  slow) sleep 6; vm "Omar's VM ü" running true true null ;;
  none) echo "sed: /Users/x/Documents/Old VM/settings.conf: Operation not permitted" >&2; exit 1 ;;
  other) vm "Another" running true true null ;;
  unreachable) vm "Omar's VM ü" running false true '"ssh: no route to host"' ;;
  not-setup) vm "Omar's VM ü" running true false null ;;
esac
SH
chmod 755 "$T/mac/omacvm"
( cd "$R/src/bridge/mac" && swiftc -O -swift-version 5 -target arm64-apple-macos13.0 -o "$T/lookup-bridge" \
    cli_run.swift control_policy.swift control.swift touchid_policy.swift touchid_theme.swift tests/lookup/main.swift ) 2>"$T/swiftc" ||
  { grep error: "$T/swiftc"; echo "FAIL the Bridge's control code does not build with tests/lookup"; exit 1; }
real() {   # MODE [AGAIN] -> bridge_lookup, a Bridge that just started
  stop_bridge; echo "$1" > "$T/mode"; : > "$LOG"
  OMACVM_CONTROL_CLI=$T/mac/omacvm "$T/lookup-bridge" "$OMA_BRIDGE_SUPPORT" >> "$LOG" 2>&1 & PID=$!
  up "the stand-in Bridge"
  BRIDGE_LOOKUP_AGAIN=${2:-2} bridge_lookup "$VM" "$LOG"
}
TAB=$'\t'
real ok > "$T/out"; expect "the Bridge has the VM (a name with a space, a quote and an umlaut)" "ok${TAB}OmacVM Bridge finds this VM by its own look*" "$(cat "$T/out")"
grep -q "control: GET /omacvm/updates from relay (Omar's VM ü): 200" "$LOG" || { echo "FAIL the request is not the app's own"; fails=$((fails + 1)); }
real none > "$T/out"; expect "#884: the Bridge's run gives no list: fails, and says why" \
  "fail${TAB}OmacVM Bridge refuses every request of this VM*no such OmacVM.app VM*failed at ??:??:??: omacvm vms --json gave no list: exit 1; stderr: sed: /Users/x/Documents/Old VM/settings.conf: Operation not permitted" "$(cat "$T/out")"
expect "... without the Bridge's log: no Mac path" "fail${TAB}*no such OmacVM.app VM" "$(BRIDGE_LOOKUP_AGAIN=0 bridge_lookup "$VM" "")"
# The list comes back while the check still asks (10 s after the failed run).
echo ok > "$T/mode"
expect "... a run that works again within the wait: not a failure" "warn${TAB}OmacVM Bridge answers this VM, but a look of its own at the VMs failed at*" "$(bridge_lookup "$VM" "$LOG")"
real other > "$T/out"; expect "a list without this VM" "fail${TAB}*no such OmacVM.app VM*" "$(cat "$T/out")"
real unreachable > "$T/out"; expect "a VM the Bridge cannot reach" "fail${TAB}*the Mac cannot reach this VM: ssh: no route to host*omacvm check again then)" "$(cat "$T/out")"
real not-setup > "$T/out"; expect "a VM OmacVM did not set up" "fail${TAB}*omacvm apply --vm \"$VM\"*" "$(cat "$T/out")"
real slow 0 > "$T/out"; expect "a run that takes 6 s: waited for while the Bridge says it is looking" "ok${TAB}*" "$(cat "$T/out")"
[[ ! -s $T/other ]] || { echo "FAIL the Bridge ran more than omacvm vms --json: $(cat "$T/other")"; fails=$((fails + 1)); }
stop_bridge
grep -qF 'let lookingText = " (the Mac is looking at its VMs again' "$R/src/bridge/mac/control.swift" ||
  { echo "FAIL control.swift says 'looking' in other words now: src/lib/bridge-lookup.sh waits for them"; fails=$((fails + 1)); }

# ---- 2. made-up answers ----
cat > "$T/fake.py" <<'PY'
import os, socket, sys
path, answer, seen = sys.argv[1:4]
s = socket.socket(socket.AF_UNIX); s.bind(path); s.listen(8)
while True:
    c, _ = s.accept()
    d = b""
    while b"\r\n\r\n" not in d:
        n = c.recv(4096)
        if not n: break
        d += n
    open(seen, "wb").write(d)
    a = open(answer, "rb").read()
    if a:
        code, _, body = a.partition(b" ")
        c.sendall(b"HTTP/1.1 " + code + b" X\r\nContent-Length: " + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body)
    c.close()
PY
PY=$(tools_python 2>/dev/null) || PY=/usr/bin/python3
: > "$T/answer"
"$PY" "$T/fake.py" "$SOCK" "$T/answer" "$T/seen" > "$LOG" 2>&1 & PID=$!
up "the stand-in socket"
# curl's command line, to see that no secret is on it.
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> "%s/args"\nexec /usr/bin/curl "$@"\n' "$T" > "$T/bin/curl"; chmod +x "$T/bin/curl"
says() { printf '%s' "$1" > "$T/answer"; PATH=$T/bin:$PATH BRIDGE_LOOKUP_AGAIN=0 BRIDGE_LOOKUP_LOOKING=0 bridge_lookup "$VM" ""; }
expect "200" "ok${TAB}*" "$(says '200 {"omacvm": "3.8.1"}')"
grep -aq "^GET /omacvm/updates HTTP/1.1" "$T/seen" && grep -aqF "Authorization: Bearer $(cat "$OMA_BRIDGE_SUPPORT/token")" "$T/seen" &&
  grep -aqF "X-OmacVM-Relay: $(cat "$OMA_BRIDGE_SUPPORT/relay-key")" "$T/seen" && grep -aqF "X-OmacVM-App-VM: $(printf %s "$VM" | base64)" "$T/seen" ||
  { echo "FAIL the request lacks the app's headers:"; cat "$T/seen"; fails=$((fails + 1)); }
if grep -qF -e "$(cat "$OMA_BRIDGE_SUPPORT/token")" -e "$(cat "$OMA_BRIDGE_SUPPORT/relay-key")" "$T/args"; then
  echo "FAIL a secret is on curl's command line"; fails=$((fails + 1)); else echo "ok   no secret on a command line"; fi
expect "a Bridge that does not know the request" "skip${TAB}*older than this omacvm*" "$(says '404 {"error": "not found"}')"
expect "a Bridge of another protocol" "skip${TAB}*protocol*" "$(says '409 {"code": "proto", "error": "too old"}')"
expect "too many requests" "skip${TAB}not known*" "$(says '429 {"code": "rate", "error": "too many"}')"
expect "another relay key" "fail${TAB}OmacVM Bridge refuses OmacVM.app's requests (ask through the port)*" "$(says '403 {"code": "app-vm", "error": "ask through the port"}')"
expect "another token" "fail${TAB}*missing or wrong bearer token*" "$(says '401 {"error": "missing or wrong bearer token"}')"
expect "no omacvm for the Bridge" "fail${TAB}*not set up for the control centre" "$(says '503 {"code": "no-cli", "error": "not set up for the control centre"}')"
expect "an error with a tab and a line end stays one field" "fail${TAB}*a b c" "$(says '409 {"code": "ambiguous-vm", "error": "a\tb\nc\n"}')"
expect "no answer at all" "fail${TAB}*does not answer on its socket*" "$(says '')"
stop_bridge
"$PY" -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCK"
expect "a socket nobody listens on (a Bridge that crashed)" "fail${TAB}*does not answer on its socket*" "$(says '')"
chmod 755 "$OMA_BRIDGE_SUPPORT"; : > "$T/args"
expect "a folder others can open: said, the keys not sent" "warn${TAB}*not private*" "$(says '')"
[[ ! -s $T/args ]] || { echo "FAIL asked all the same"; fails=$((fails + 1)); }
chmod 700 "$OMA_BRIDGE_SUPPORT"; rm -f "$SOCK"
expect "a Bridge from before the relay socket" "skip${TAB}not asked*omacvm update" "$(says '')"
expect "no VM name (--ip)" "skip${TAB}no VM name*" "$(VM="" says '')"

# ---- 3. check.sh's lines ----
ck=$(awk '/^# What the Bridge itself gets/ { on = 1 } on && /^FEATURE=camera$/ { exit } on { print }' "$R/src/cmd/check.sh")
[[ $ck == *bridge_lookup* ]] || { echo "FAIL check.sh: no line for the Bridge's own lookup"; fails=$((fails + 1)); }
row() {   # CONTROL-CENTRE TOUCH-ID RUNNING MAC_ONLY BRIDGE_OLD ANSWER
  ( CC=$1 TID=$2 RUN=$3 MAC_ONLY=$4 BRIDGE_OLD=$5 ANSWER=$6 L_BRIDGE=x BRIDGE_LOG=$LOG
    feat() { case $1 in control_centre) echo "$CC" ;; touch_id) echo "$TID" ;; esac; }
    running() { (( RUN )); }
    bridge_lookup() { printf '%s\tlog=%s\n' "$ANSWER" "${2:+yes}"; }
    ok() { echo "ok $FEATURE $1: $2"; }; warn() { echo "warn $FEATURE $1: $2"; }
    bad() { echo "fail $FEATURE $1: $2"; }; skip() { echo "skip $FEATURE $1: $2"; }
    eval "$ck" )
}
expect "check: on the control centre's row" "ok control-centre Bridge finds this VM: log=yes" "$(row on on 1 0 "" ok)"
expect "check: a refusal fails" "fail control-centre Bridge finds this VM: log=yes" "$(row on off 1 0 "" fail)"
expect "check: a warning warns" "warn control-centre Bridge finds this VM: log=yes" "$(row on off 1 0 "" warn)"
expect "check: only Touch ID on: its row" "ok touch-id Bridge finds this VM: log=yes" "$(row off on 1 0 "" ok)"
expect "check: neither on: no line" "" "$(row off off 1 0 "" ok)"
expect "check: the Bridge not running: skipped (its own line fails)" "skip control-centre Bridge finds this VM: not asked*" "$(row on off 0 0 "" ok)"
expect "check --mac-only (also what the VM's control centre gets): nothing from the Bridge's log" "fail control-centre Bridge finds this VM: log=" "$(row on off 1 1 "" fail)"
expect "check: a Bridge whose log is another one's: not read" "fail control-centre Bridge finds this VM: log=" "$(row on off 1 0 77 fail)"
(( fails == 0 )) && echo "bridge lookup: all passed" || { echo "bridge lookup: $fails failed"; exit 1; }
