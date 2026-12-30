#!/bin/bash
# A close() the Mac holds back (a content filter, e.g. Little Snitch) must not
# freeze the VM: libslirp closes the guest's sockets off the main loop.
# Usage: test-slirp-close-stall.sh QEMU [--old]
#   QEMU   a runtime's qemu-system-aarch64 (or OmacVM), signed ad hoc: the test
#          injects the wait with DYLD_INSERT_LIBRARIES, which the hardened
#          runtime of a release app refuses.
#   --old  the runtime has no fix: the freeze must reproduce.
# One idle QEMU without a guest or CPU; nothing leaves the Mac.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
qemu=${1:?usage: test-slirp-close-stall.sh QEMU [--old]}
work=$(mktemp -d "${TMPDIR:-/tmp}/slirp-close-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
cc -dynamiclib -O2 -Wall -Werror -o "$work/close-stall-inject.dylib" "$here/close-stall-inject.c"
cases="fixed flood"
[[ ${2:-} != --old ]] || cases=hang
for case in $cases; do
  python3 "$here/slirp-close-stall.py" --qemu "$qemu" --inject "$work/close-stall-inject.dylib" --case "$case"
done
