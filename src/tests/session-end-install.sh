#!/bin/bash
# The guest installers when the desktop session ends under them. Update VM starts
# the VM without a display: with autologin the desktop begins, finds no graphics
# and ends, and systemd cancels a user service's start or restart that runs then
# ("Job for omacvm-bridge-osd.service canceled."). That stopped the whole update
# (3.8.1 and older). The restart is taken from src/bridge/guest/install.sh as it
# is, with a stand-in systemctl; and no installer that root runs may start or
# restart a user service without saying what happens when that fails.
#   src/tests/session-end-install.sh
#   OMACVM_SRC=DIR src/tests/session-end-install.sh   against another checkout's src/
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
SRC=$(cd "${OMACVM_SRC:-$R}/src" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-session-end.XXXXXX")
trap 'rm -rf "$T"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# The restart, with its continuation lines, up to the blank line after it.
awk '/^systemctl --user -M "\$U@" restart omacvm-bridge-osd\.service/ {on=1} on && /^$/ {exit} on {print}' \
  "$SRC/bridge/guest/install.sh" > "$T/restart.sh"
[[ -s $T/restart.sh ]] || { echo "FAIL no restart of omacvm-bridge-osd.service in bridge/guest/install.sh"; exit 1; }
mkdir "$T/bin"
cat > "$T/bin/systemctl" <<'S'
#!/bin/bash
echo "$*" >> "$T/calls"
if (( $(wc -l < "$T/calls") <= CANCELED )); then echo "Job for omacvm-bridge-osd.service canceled." >&2; exit 1; fi
S
printf '#!/bin/bash\n' > "$T/bin/sleep"
chmod +x "$T/bin/systemctl" "$T/bin/sleep"
run() {   # CANCELED: how many restarts the ending session takes with it -> OUT, RC, N (restarts asked for)
  : > "$T/calls"
  OUT=$(T=$T CANCELED=$1 U=tester PATH="$T/bin:$PATH" bash -c 'set -euo pipefail; source "$T/restart.sh"; echo "the install goes on"' 2>&1); RC=$?
  N=$(wc -l < "$T/calls" | tr -d ' ')
}
run 0
[[ $RC == 0 && $N == 1 && $OUT == "the install goes on" ]] && ok "a restart that works: once, nothing said" || bad "a restart that works: exit $RC, $N restarts, $OUT"
run 1
[[ $RC == 0 && $N == 2 && $OUT == *"the install goes on" && $OUT != *"next desktop session"* ]] && ok "canceled by the ending session: once more, the install goes on" || bad "canceled once: exit $RC, $N restarts, $OUT"
run 9
[[ $RC == 0 && $N == 2 && $OUT == *"next desktop session"*"the install goes on" ]] && ok "canceled twice: says so, the install goes on" || bad "canceled twice: exit $RC, $N restarts, $OUT"

# Every installer root runs (not Omanotch's: the user's own service runs that one, in the session; not
# check.sh, which starts nothing and only names such a command).
n=0 open=0
while IFS= read -r l; do
  n=$((n + 1))
  [[ $l == *'||'* || $l =~ :[[:space:]]*(if|elif|while|until)[[:space:]] ]] ||
    { bad "a user service that does not start stops the install: ${l#"$SRC/"}"; open=1; }
done < <(find "$SRC" -path "$SRC/omanotch" -prune -o -path '*/guest/*' -name '*.sh' ! -path '*/tests/*' ! -name check.sh -print0 |
  LC_ALL=C xargs -0 grep -nE '(systemctl --user( -M "\$U@")?|user_ctl|"\$\{uc\[@\]\}") (--no-block )?(start|restart|try-restart|enable --now)' /dev/null |
  grep -vE '^[^:]*:[0-9]+:[[:space:]]*#')
if (( n < 10 )); then bad "only $n starts of user services found: the pattern no longer fits"
elif (( ! open )); then ok "every start of a user service in the installers says what happens when it fails ($n looked at)"; fi
exit $fail
