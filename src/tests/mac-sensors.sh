#!/bin/bash
# Mac Activity: what the Bridge reads of the Mac (src/bridge/mac/sensors.swift,
# on a Mac) and the box that shows it in the VM (src/bridge/guest/omacvm-mac-monitor,
# on a pseudo-terminal, against a made-up omacvm-bridge). No Bridge, no VM, no permission.
#   src/tests/mac-sensors.sh [--live]   --live: this Mac's own numbers, every 2 s
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
if [[ $(uname -s) == Darwin ]]; then
  T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
  swiftc -O -swift-version 5 -target arm64-apple-macos13.0 -o "$T/sensors" "$R/src/bridge/mac/sensors.swift" "$R/src/bridge/mac/tests/sensors/main.swift"
  "$T/sensors" "$@"
fi
python3 -I "$R/src/tests/mac-monitor.py" "$R/src/bridge/guest/omacvm-mac-monitor"
