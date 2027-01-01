#!/bin/bash
# The VM's time zone follows the Mac's (src/bridge/guest/omacvm-timezone):
# start, changes, a zone set by hand kept, bad zones ignored, a refused set
# (timezone.py, a stand-in for /, the Bridge client and timedatectl). Then the
# Bridge sends the zone ("timezone" feed, GET /timezone), the guest check reads
# the agent's state, and guest/install.sh replaces an older agent before
# anything else, also for a repair of another feature.
set -euo pipefail
cd "$(dirname "$0")/../.."
fail=0
python3 -I src/tests/timezone.py src/bridge/guest/omacvm-timezone || fail=1
grep -q 'Feed(event: "timezone"' src/bridge/mac/main.swift && grep -q 'case ("GET", "/timezone")' src/bridge/mac/server.swift &&
  grep -q 'NSSystemTimeZoneDidChange' src/bridge/mac/main.swift && echo "ok   the Bridge sends the Mac's zone (feed, GET /timezone, on change)" ||
  { echo "FAIL the Bridge's timezone feed or route is missing"; fail=1; }
grep -q 'omacvm-timezone --status' src/guest/check.sh && echo "ok   omacvm check reads the agent's state" ||
  { echo "FAIL no time zone line in src/guest/check.sh"; fail=1; }

# The agent of 3.9.0 ran the client in OmacVM's copy of src/. That one needs
# omacvm-bridge-http now, which only the Bridge's own part builds.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
I=src/guest/install.sh
block=$(sed -n '/^# ---- the time zone service from before/,/^# ---- end of the time zone service/p' "$I" | sed "s|/usr/local/bin/|$T/|")
run() {   # as guest/install.sh, with systemctl's calls in $T/calls
  : > "$T/calls"
  R=$PWD/src T=$T bash -euo pipefail -c 'systemctl() { echo "$*" >> "$T/calls"; }'$'\n'"$block" && cat "$T/calls"
}
first=$(grep -nE '^(MV=|log\(\)|"\$R/)' "$I" | head -1 | cut -d: -f1)
[[ -n $block && $(grep -n '^# ---- end of the time zone service' "$I" | cut -d: -f1) -lt $first ]] &&
  echo "ok   guest/install.sh: the agent goes in before the first step" || { echo "FAIL the agent's block is missing or not first"; fail=1; }
calls=$(run) && [[ -z $calls && ! -e $T/omacvm-timezone ]] && echo "ok   no agent (the Bridge is off): none goes in" ||
  { echo "FAIL without an agent: $calls"; fail=1; }
echo 'CLIENT = "/usr/local/share/omacvm/bridge/guest/omacvm-bridge"' > "$T/omacvm-timezone"
calls=$(run) && [[ $calls == "try-restart omacvm-timezone.service" ]] && cmp -s "$T/omacvm-timezone" src/bridge/guest/omacvm-timezone &&
  echo "ok   an older agent is replaced and restarted" || { echo "FAIL an older agent: $calls"; fail=1; }
calls=$(run) && [[ -z $calls ]] && echo "ok   the same agent runs on" || { echo "FAIL the same agent: $calls"; fail=1; }
grep -q '"/usr/local/bin/omacvm-bridge"' src/bridge/guest/omacvm-timezone && echo "ok   the agent runs the installed client" ||
  { echo "FAIL the agent does not run /usr/local/bin/omacvm-bridge"; fail=1; }
exit $fail
