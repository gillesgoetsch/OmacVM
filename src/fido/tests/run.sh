#!/bin/bash
# security-key, VM side, without a VM: the helper's frames, UHID and states
# (test_omacvm_fido.py), the same under generated input and random event
# orders (test_omacvm_fido_simulated.py), and the VM step (install-test.sh).
#   src/fido/tests/run.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
cd "$here"
python3 test_omacvm_fido.py
python3 test_omacvm_fido_simulated.py
"$here/install-test.sh"
