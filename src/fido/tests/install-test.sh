#!/bin/bash
# security-key's VM step without a VM: src/fido/guest/install.sh on, --status,
# off, with every path under a scratch folder (OMACVM_FIDO_ROOT) and
# systemctl and udevadm as stand-ins that log their calls.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-fido-install.XXXXXX")
trap 'rm -rf -- "${t:?}"' EXIT
mkdir -p "$t/bin" "$t/root"
for tool in systemctl udevadm; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$tool" "$t" > "$t/bin/$tool"
done
chmod +x "$t/bin/"*
export PATH="$t/bin:$PATH" OMACVM_FIDO_ROOT="$t/root"
fail=0
expect() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: wanted [$2], got [$3]"; fail=1; fi; }
calls() { grep -c "$1" "$t/calls" || true; }
I="$here/../guest/install.sh"
R=$t/root
expect "status before: off" "off" "$("$I" --status | cut -d' ' -f1)"
"$I" off > "$t/out" 2>&1 || { cat "$t/out"; fail=1; }
expect "off before on: silent, nothing called" "" "$(cat "$t/calls" 2>/dev/null; cat "$t/out")"
"$I" on > "$t/out" 2>&1 || { cat "$t/out"; fail=1; }
expect "on: helper, unit, rule" "3" "$(ls "$R/usr/local/lib/omacvm/omacvm-fido" "$R/etc/systemd/system/omacvm-fido.service" "$R/etc/udev/rules.d/70-omacvm-fido.rules" 2>/dev/null | wc -l | tr -d ' ')"
expect "on: helper executable" "yes" "$([[ -x $R/usr/local/lib/omacvm/omacvm-fido ]] && echo yes)"
expect "on: status ok" "ok" "$("$I" --status | cut -d' ' -f1)"
expect "on: enabled" "1" "$(calls '^systemctl enable omacvm-fido.service')"
expect "on: rule loaded and ports triggered" "2" "$(calls '^udevadm control --reload\|^udevadm trigger --subsystem-match=virtio-ports')"
expect "on: restarted (its files are new)" "1" "$(calls '^systemctl restart omacvm-fido.service')"
: > "$t/calls"
"$I" on > /dev/null 2>&1
expect "on again: no restart (idempotent)" "0" "$(calls '^systemctl restart')"
expect "on again: started if down" "1" "$(calls '^systemctl start omacvm-fido.service')"
expect "on again: no udev reload" "0" "$(calls '^udevadm')"
echo "# older" >> "$R/usr/local/lib/omacvm/omacvm-fido"
expect "older helper: status needed" "needed" "$("$I" --status | cut -d' ' -f1)"
: > "$t/calls"
"$I" on > /dev/null 2>&1
expect "changed helper: replaced, restarted" "ok 1" "$("$I" --status | cut -d' ' -f1) $(calls '^systemctl restart omacvm-fido.service')"
rm "$R/etc/udev/rules.d/70-omacvm-fido.rules"
expect "missing rule: status needed" "needed" "$("$I" --status | cut -d' ' -f1)"
"$I" on > /dev/null 2>&1
mkdir -p "$R/dev/virtio-ports" && : > "$R/dev/virtio-ports/org.omacvm.fido"
printf '#!/bin/sh\necho "systemctl $*" >> "%s/calls"\ncase $1 in start|restart) exit 1;; esac\n' "$t" > "$t/bin/systemctl"
expect "the port there, the relay does not start: on fails" "1" "$("$I" on > /dev/null 2>&1; echo $?)"
rm -r "$R/dev"
expect "no port, the same: on goes on" "0" "$("$I" on > /dev/null 2>&1; echo $?)"
: > "$t/calls"
"$I" off > /dev/null 2>&1
expect "off: status off" "off" "$("$I" --status | cut -d' ' -f1)"
expect "off: stopped and disabled" "1" "$(calls '^systemctl disable --now omacvm-fido.service')"
expect "off: nothing left" "" "$(cd "$R" && find . -type f | sort | tr '\n' ' ')"
"$I" off > /dev/null 2>&1 && echo "ok   off again: silent" || { echo "FAIL off again"; fail=1; }
expect "bad action: usage" "2" "$("$I" maybe > /dev/null 2>&1; echo $?)"
exit $fail
