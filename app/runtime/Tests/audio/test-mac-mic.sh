#!/bin/bash
# QEMU's recorder for the Mac's microphone: qemu-mac-mic-logic.patch makes
# audio/omacvm-mac-mic.h in an empty folder and test-mac-mic.c runs against it,
# with a made-up device. No microphone and no permission needed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
patches=$(cd "$here/../../patches" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-mac-mic.XXXXXX")
trap 'rm -rf "$work"' EXIT
patch -s -d "$work" -p1 -f -i "$patches/qemu-mac-mic-logic.patch"
cc -std=gnu11 -Wall -Wextra -Wno-unused-parameter -Werror -I"$work/audio" \
  "$here/test-mac-mic.c" -o "$work/test-mac-mic" \
  -framework AudioToolbox -framework CoreAudio -framework CoreFoundation
"$work/test-mac-mic"
