#!/bin/bash
# A real QEMU records from a made-up microphone (qemu-mac-mic.patch): a start,
# the VM paused, another default input, a microphone that is gone, stops or
# fails, one that refuses again and again, and a voice that ends during a start.
# Usage: test-mac-mic-qemu.sh QEMU
#   QEMU  a runtime's qemu-system-aarch64 (ad hoc, without the hardened runtime)
# No guest system, no real microphone, no permission, no sound. About a minute.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
qemu=${1:?usage: test-mac-mic-qemu.sh QEMU}
# A QEMU that records through SDL would take the Mac's own microphone.
grep -q "the Mac's microphone did not start" "$qemu" || {
  echo "test-mac-mic-qemu: $qemu does not record straight from CoreAudio (qemu-mac-mic.patch)" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-mac-mic-qemu.XXXXXX")
trap 'rm -rf "$work"' EXIT
cc -dynamiclib -Wall -Werror -o "$work/slowmic.dylib" "$here/slow-capture-start.c" -framework CoreAudio
codesign -s - -f "$work/slowmic.dylib" 2>/dev/null
python3 "$here/mac-mic-qemu.py" --qemu "$qemu" --mic "$work/slowmic.dylib"
