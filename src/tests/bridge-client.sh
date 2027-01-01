#!/bin/bash
# Offline test of the VM's Bridge client (src/bridge/guest/omacvm-bridge and
# omacvm-bridge-http.c) against a stand-in Bridge on 127.0.0.1:
# 1. each command's request, its output and its exit code;
# 2. the token goes only to a Bridge that proved it knows it, for the address
#    the client asked;
# 3. a Bridge that hangs, breaks off or is not there ends in an error, soon;
# 4. a command starts no other program;
# 5. which network the Mac is on (the VM's routes);
# 6. `events` reads from the session's omacvm-bridge-events, one stream from
#    the Mac for every reader, and straight from the Mac without it.
#   src/tests/bridge-client.sh     (OMACVM_TEST_CFLAGS=-fsanitize=address,undefined)
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
G=$R/src/bridge/guest
T=$(mktemp -d); trap '{ kill ${PID:-} ${EV:-}; wait; } 2>/dev/null; rm -rf "$T"' EXIT
fail=0
is() { if [[ $2 == "$3" ]]; then echo "ok    $1"; else echo "FAIL  $1: want '$2', got '$3'"; fail=1; fi; }   # WHAT WANT GOT

export OMACVM_BRIDGE_HTTP=$T/omacvm-bridge-http
# shellcheck disable=SC2086
cc -O2 -Wall -Wextra -Werror ${OMACVM_TEST_CFLAGS:-} -I"$R/src/omanotch/guest/notchcast" -o "$OMACVM_BRIDGE_HTTP" "$G/omacvm-bridge-http.c" ||
  { echo "FAIL  omacvm-bridge-http does not build"; exit 1; }

# The stand-in: answers as $T/mode says, writes each request that is not /proof
# to $T/requests, and "token" to $T/leaks when one came without a good proof.
cat > "$T/bridge.py" <<'PY'
import hashlib, hmac, socket, socketserver, sys, time
D = sys.argv[1]
def rd(name, mode="r"):
    with open(f"{D}/{name}", mode) as f:
        return f.read()
def answer(code, body, length=None):
    return (f"HTTP/1.1 {code} X\r\nContent-Type: application/json\r\ncontent-length: {len(body) if length is None else length}\r\n"
            "Connection: close\r\n\r\n").encode() + body
class H(socketserver.BaseRequestHandler):
    def handle(self):
        mode, s, buf = rd("mode").strip(), self.request, b""
        if mode == "hang":
            time.sleep(30); return
        while b"\r\n\r\n" not in buf:
            k = s.recv(65536)
            if not k: return
            buf += k
        head, body = buf.split(b"\r\n\r\n", 1)
        lines = head.decode().split("\r\n")
        method, path, _ = lines[0].split()
        h = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:]}
        if path.startswith("/proof?nonce="):
            token = rd("token", "rb").strip()
            addr = "192.168.77.1" if mode == "other-address" else "127.0.0.1"
            if mode == "wrong-proof": token = b"x" * 48
            p = hmac.new(token, f"omacvm-bridge mac {addr} {path[13:]}".encode(), hashlib.sha256).hexdigest()
            if mode == "no-proof": return s.sendall(answer(404, b'{"error":"not found"}\n'))
            if mode == "short-proof": p = p[:63]
            s.sendall(answer(200, b'{"proof": "%s"}\n' % p.encode()))
            if mode == "keeps-open": time.sleep(3)
            return
        if mode in ("other-address", "wrong-proof", "no-proof", "short-proof"):
            open(f"{D}/leaks", "a").write("token\n")
        if h.get("authorization") != "Bearer " + rd("token").strip(): return s.sendall(answer(401, b'{"error":"token"}\n'))
        if mode == "no-answer": return
        want = int(h.get("content-length", 0))
        while len(body) < want: body += s.recv(65536)
        shown = body.decode() if len(body) < 200 else hashlib.sha256(body).hexdigest()
        with open(f"{D}/requests", "a") as f:
            f.write(" ".join([method, path, h.get("content-type", "-"), h.get("x-omarchy-theme", "-"), shown]) + "\n")
        if mode == "late": time.sleep(30)
        if mode == "error": return s.sendall(answer(409, b'{"error":"no"}\n'))
        if mode == "events":
            s.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nretry: 3000\n\nevent: wifi\ndata: {}\n\n")
            time.sleep(4); return
        if mode == "cut": return s.sendall(answer(200, b'{"ok":', 40))
        if mode == "large": return s.sendall(answer(200, b"y" * 300000))
        out = answer(200, b'{"ok":true}\n')
        if mode == "slow":
            for i in range(len(out)): s.sendall(out[i:i + 1]); time.sleep(0.002)
            return
        if mode == "no-length": out = b"HTTP/1.1 200 OK\r\n\r\n" + b'{"ok":true}\n'
        s.sendall(out)
        if mode == "keeps-open": time.sleep(3)
class S(socketserver.ThreadingTCPServer):
    daemon_threads = True
    request_queue_size = 64
s = S(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
PY
printf '%048d\n' 7 > "$T/token"; echo ok > "$T/mode"
python3 "$T/bridge.py" "$T" > "$T/port" 2> "$T/bridge.err" & PID=$!
for _ in $(seq 300); do [[ -s $T/port ]] && break; sleep 0.1; done
PORT=$(cat "$T/port"); [[ $PORT =~ ^[0-9]+$ ]] || { echo "FAIL  the stand-in Bridge did not start"; exit 1; }
export OMACVM_BRIDGE_URL=http://127.0.0.1:$PORT OMACVM_BRIDGE_TOKEN_FILE=$T/token
export OMACVM_VM_TYPE=app XDG_RUNTIME_DIR=$T

BASH_BIN=$(command -v bash)
bridge() { "$BASH_BIN" "$G/omacvm-bridge" "$@"; }
# run MODE ARGS...: exit code|stdout|requests that arrived, one line
run() {
  local rc=0; echo "$1" > "$T/mode"; shift; : > "$T/requests"
  bridge "$@" > "$T/out" 2> "$T/err" || rc=$?
  RC=$rc OUT=$(tr '\n' '~' < "$T/out") SENT=$(cat "$T/requests")
}

# 1. ~: a newline. The Bridge ends its JSON with one, the client adds its own.
sends() {   # REQUEST ARGS...
  local want=$1; shift; run ok "$@"
  is "$*" "0|{\"ok\":true}~~|$want" "$RC|$OUT|$SENT"
}
J=application/json
sends "GET /state - - " state
sends "GET /scan - - " scan
sends "GET /scan?cached=1 - - " scan --cached
sends "GET /audio - - " audio
sends "GET /display - - " display
sends "GET /timezone - - " timezone
sends "GET /bluetooth - - " bluetooth
sends "GET /display/external - - " external
sends "GET /logo - - " logo
sends "GET /events - - " events --direct
sends "GET /events?osd=external - - " events --direct --external
sends "POST /logo $J - {\"mode\": \"off\"}" logo '{"mode": "off"}'
sends "POST /audio/volume $J - {\"delta\": 0.0500}" volume +5
sends "POST /audio/volume $J - {\"delta\": -0.0625}" volume -6.25
sends "POST /audio/volume $J - {\"volume\": 0.4000}" volume 40
sends "POST /audio/volume $J - {\"volume\": 0.0800}" volume 08
sends "POST /audio/volume $J - {\"volume\": 0.6000, \"scope\": \"input\"}" mic-volume 60
sends "POST /audio/mute $J - {\"muted\": \"toggle\"}" mute
sends "POST /audio/mute $J - {\"muted\": true}" mute on
sends "POST /audio/mute $J - {\"muted\": false, \"scope\": \"input\"}" mic-mute off
sends "POST /audio/output $J - {\"uid\": \"A:b\"}" output A:b
sends "POST /audio/input $J - {\"uid\": \"A:b\"}" input A:b
sends "POST /display/brightness $J - {\"delta\": -0.0500}" brightness -5
sends "POST /display/brightness $J - {\"brightness\": 1.0000}" brightness 100
sends "POST /display/external-brightness $J - {\"delta\": 5}" external-brightness +05
sends "POST /display/external-brightness $J - {\"brightness\": 12.5}" external-brightness 12.5
sends "POST /display/night-shift $J - {\"enabled\": \"toggle\"}" night-shift
sends "POST /display/night-shift $J - {\"enabled\": true, \"strength\": 0.7000}" night-shift on strength 70
sends "POST /display/night-shift $J - {\"strength\": 0.3000}" night-shift strength 30
sends "POST /display/true-tone $J - {\"enabled\": false}" true-tone off
sends "POST /bluetooth/power $J - {\"enabled\": true}" bluetooth power on
sends "POST /bluetooth/connect $J - {\"address\": \"AA:BB:CC:DD:EE:FF\"}" bluetooth connect AA:BB:CC:DD:EE:FF
sends "POST /bluetooth/settings $J - {}" bluetooth settings
sends "POST /notifications/dismiss $J - {}" notifications dismiss
sends "GET /wifi/password - - " password
if command -v jq >/dev/null; then sends "GET /wifi/password?ssid=a%20%26b - - " password 'a &b'; fi
head -c 3000000 /dev/urandom > "$T/image"
sum=$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$T/image")
sends "POST /wallpaper application/octet-stream tokyo night $sum" wallpaper "$T/image" "tokyo night"
: > "$T/empty"
sends "POST /wallpaper application/octet-stream  " wallpaper "$T/empty"

refused() { run ok "$@"; is "refused: $*" "2||" "$RC|$OUT|$SENT"; }
refused volume; refused volume five; refused volume +5x; refused brightness 5e1; refused mute maybe; refused mic-mute On
refused night-shift strength; refused night-shift on strength x; refused bluetooth power up; refused bluetooth connect AA:BB; refused notifications
run ok output; is "output without a device" "1||" "$((RC != 0))|$OUT|$SENT"
run ok nothing; is "an unknown command: the help" "2|omacvm-bridge (guest side)" "$RC|${OUT:0:26}"

run error state; is "an error from the Bridge: curl's 22, its JSON" '22|{"error":"no"}~|curl: (22) The requested URL returned error: 409' "$RC|$OUT|$(cat "$T/err")"
run error scan --cached; is "... and nothing else asked" "22|GET /scan?cached=1 - - " "$RC|$SENT"
run slow state; is "an answer byte by byte" '0|{"ok":true}~~' "$RC|$OUT"
run no-length state; is "an answer without a length" '0|{"ok":true}~~' "$RC|$OUT"
run large state; is "a large answer" "0 300001" "$RC $(($(wc -c < "$T/out")))"
SECONDS=0; run keeps-open state; is "a connection that stays open is not waited for" "0 1" "$RC $((SECONDS < 3))"

# Ten at once.
echo ok > "$T/mode"; : > "$T/requests"; pids=()
for _ in 1 2 3 4 5 6 7 8 9 10; do bridge volume +5 > /dev/null & pids+=($!); done
bad=0; for p in "${pids[@]}"; do wait "$p" || bad=1; done
is "ten at once" "0 10" "$bad $(($(wc -l < "$T/requests")))"

# 2. SHA-256 and HMAC against Python's, with keys below, at and above a block.
for n in 1 32 48 63 64 65 127 200; do
  head -c "$n" /dev/zero | tr '\0' k > "$T/token"
  run ok state; is "a token of $n characters" 0 "$RC"
done
printf ' \n' >> "$T/token"; run ok state; is "a token with space at its end" 0 "$RC"
printf '%048d\n' 7 > "$T/token"
no="1||omacvm-bridge: $OMACVM_BRIDGE_URL did not prove it is OmacVM's Bridge (an older Bridge? omacvm update); token not sent"
for m in wrong-proof other-address no-proof short-proof; do
  run "$m" volume +5; is "$m" "$no" "$RC|$OUT|$(cat "$T/err")"
done
is "no token to any of them" "" "$(cat "$T/leaks" 2>/dev/null)"
OMACVM_BRIDGE_TOKEN_FILE=$T/none run ok state; is "no token here" "$no" "$RC|$OUT|$(cat "$T/err")"
OMACVM_BRIDGE_TOKEN_FILE=$T/empty run ok state; is "an empty token" "$no" "$RC|$OUT|$(cat "$T/err")"
is "the token is on no command line" "" "$(grep -n 'Bearer' "$G/omacvm-bridge")"

# 3. The proof has 5 s; the answer has as long as the Bridge takes, but for -m.
SECONDS=0; run hang volume +5; is "a Bridge that hangs: an error after 5 s" "$no 1" "$RC|$OUT|$(cat "$T/err") $((SECONDS >= 4 && SECONDS < 9))"
SECONDS=0; OMACVM_BRIDGE_URL=http://127.0.0.1:1 run ok state; is "no Bridge: an error at once" "1 1" "$RC $((SECONDS < 3))"
run no-answer state; is "a connection closed without an answer" "1|" "$((RC == 52 || RC == 56))|$OUT"
run cut state; is "an answer cut short" 18 "$RC"
echo late > "$T/mode"; rc=0
"$OMACVM_BRIDGE_HTTP" -a 127.0.0.1 -t "$T/token" -m 1 "$OMACVM_BRIDGE_URL/state" 2>/dev/null || rc=$?
is "-m: too late" 28 "$rc"

# 4. With no program to find on PATH.
echo ok > "$T/mode"; : > "$T/requests"
rc=0; PATH=/nonexistent bridge volume +5 > /dev/null 2> "$T/err" || rc=$?
is "a command starts no other program" "0||1" "$rc|$(cat "$T/err")|$(($(wc -l < "$T/requests")))"

# 5. on_fast_network as it is in the client, on made-up routes.
mkdir -p "$T/net/fast" "$T/net/user"
fn=$(sed -n '/^on_fast_network() {$/,/^}$/p' "$G/omacvm-bridge")
[[ -n $fn ]] || { echo "FAIL  no on_fast_network in omacvm-bridge"; exit 1; }
routes() {   # WANT WHAT CARRIER-FAST CARRIER-USER ROUTE...
  local want=$1 what=$2; echo "$3" > "$T/net/fast/carrier"; echo "$4" > "$T/net/user/carrier"; shift 4
  { printf 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n'; printf '%b\n' "$@"; } > "$T/routes"
  is "routes: $what" "$want" "$(set -euo pipefail; ROUTES=$T/routes SYS_NET=$T/net; eval "$fn"; if on_fast_network; then echo fast; else echo user; fi)"
}
fast='fast\t00000000\t014DA8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0'
user='user\t00000000\t0202000A\t0003\t0\t0\t101\t00000000\t0\t0\t0'
routes fast "the fast network" 1 1 "$fast"
routes user "QEMU's user network" 1 1 "$user"
routes user "none" 1 1
routes fast "both: the lower metric" 1 1 "$user" "$fast"
routes user "both: the lower metric's card has no link" 0 1 "$fast" "$user"
routes user "a VPN's half of the address space is no default route" 1 1 "$user" 'fast\t00000000\t014DA8C0\t0003\t0\t0\t0\t00000080\t0\t0\t0'
routes fast "a card without a carrier file counts" 1 1 'other\t00000000\t014DA8C0\t0003\t0\t0\t50\t00000000\t0\t0\t0' "$user"

# 6. Without the socket, then with the service, then with a socket nobody serves.
SOCK=$T/omacvm-bridge-events.sock
run ok events --external; is "events without the service: from the Mac" "0|GET /events?osd=external - - " "$RC|$SENT"
printf '#!/bin/bash\nexec "%s" "%s" "$@"\n' "$BASH_BIN" "$G/omacvm-bridge" > "$T/client"; chmod +x "$T/client"
echo events > "$T/mode"; : > "$T/requests"
OMACVM_BRIDGE_CLIENT=$T/client python3 "$G/omacvm-bridge-events" 2> "$T/events.log" & EV=$!
for _ in $(seq 100); do [[ -S $SOCK ]] && break; sleep 0.1; done
OMACVM_BRIDGE_TOKEN_FILE=$T/none bridge events > "$T/reader1" & r1=$!
bridge events > "$T/reader2" & r2=$!
wait "$r1"; rc1=$?; wait "$r2"; rc2=$?
is "events: two readers, one stream from the Mac, over when it ends" "0 0 GET /events - - " "$rc1 $rc2 $(cat "$T/requests")"
for n in 1 2; do is "reader $n: the Mac's lines alone" "retry: 3000~~event: wifi~data: {}~~~" "$(tr '\n' '~' < "$T/reader$n")"; done
kill "$EV"; wait "$EV" 2>/dev/null
run ok events; is "events with a socket nobody serves: from the Mac" "0|GET /events - - " "$RC|$SENT"

(( fail == 0 )) && echo "bridge-client: all ok"
exit $fail
