#!/bin/bash
# USB security key (feature security-key, OmacVM.app only, experimental;
# docs/security-key.md), as root in the VM:
#   install.sh on        the helper omacvm-fido, its system service and the
#                        port's rule; the port comes with the VM's next start
#                        in OmacVM.app, and the rule starts the service then
#   install.sh off       remove all of that again (silent when nothing is there)
#   install.sh --status  one line: STATE DETAIL, STATE one of ok | off | needed
# Idempotent: the service restarts only when its files changed.
# Tests: src/fido/tests/run.sh (OMACVM_FIDO_ROOT puts every path under a
# scratch folder; systemctl and udevadm are stand-ins there).
set -euo pipefail
cd "$(dirname "$0")"
ACTION=${1:?usage: install.sh on|off|--status}
ROOT=${OMACVM_FIDO_ROOT:-}
HELPER=$ROOT/usr/local/lib/omacvm/omacvm-fido
UNIT=$ROOT/etc/systemd/system/omacvm-fido.service
RULE=$ROOT/etc/udev/rules.d/70-omacvm-fido.rules

status() {
  if [[ ! -f $UNIT && ! -f $HELPER && ! -f $RULE ]]; then echo "off the security key is not set up"
  elif ! cmp -s omacvm-fido "$HELPER" || ! cmp -s omacvm-fido.service "$UNIT" || ! cmp -s 70-omacvm-fido.rules "$RULE"; then
    echo "needed the security key's helper is missing or older than this OmacVM: omacvm apply"
  else echo "ok helper, service and port rule"; fi
}

case $ACTION in
  --status) status; exit 0 ;;
  on|off) ;;
  *) echo "usage: install.sh on|off|--status" >&2; exit 2 ;;
esac
(( EUID == 0 )) || [[ -n $ROOT ]] || { echo "security key: run as root" >&2; exit 1; }

if [[ $ACTION == off ]]; then
  [[ -f $UNIT || -f $HELPER || -f $RULE ]] || exit 0
  systemctl disable --now omacvm-fido.service >/dev/null 2>&1 || true
  rm -f "$UNIT" "$HELPER"
  if [[ -f $RULE ]]; then rm -f "$RULE"; udevadm control --reload >/dev/null 2>&1 || true; fi
  systemctl daemon-reload >/dev/null 2>&1 || true
  exit 0
fi

changed=0
if ! cmp -s omacvm-fido "$HELPER"; then install -Dm755 omacvm-fido "$HELPER"; changed=1; fi
if ! cmp -s omacvm-fido.service "$UNIT"; then
  install -Dm644 omacvm-fido.service "$UNIT"; changed=1
  systemctl daemon-reload >/dev/null 2>&1 || true
fi
if ! cmp -s 70-omacvm-fido.rules "$RULE"; then
  install -Dm644 70-omacvm-fido.rules "$RULE"; changed=1
  udevadm control --reload >/dev/null 2>&1 || true
  udevadm trigger --subsystem-match=virtio-ports >/dev/null 2>&1 || true
fi
systemctl enable omacvm-fido.service >/dev/null 2>&1 || true
# Started now when this start already has the port (switched on while
# stopped), and then it must run; without it the unit's condition keeps it
# down until the port's rule starts it.
start=start; (( changed )) && start=restart
if [[ -e $ROOT/dev/virtio-ports/org.omacvm.fido ]]; then
  systemctl "$start" omacvm-fido.service >/dev/null 2>&1 \
    || { echo "security key: the relay did not start: journalctl -u omacvm-fido" >&2; exit 1; }
else
  systemctl "$start" omacvm-fido.service >/dev/null 2>&1 || true
fi
