#!/bin/bash
# The guest's timers on time (ADR 0083): the function of qemu-hvf-vcpu-timers.patch
# on threads like QEMU's vCPU threads (test-vcpu-timers.c). They get latency tier 0,
# keep their priority, and stay so in the clock saver's group and out of it again.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
patches=$(cd "$here/../../patches" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-vcpu-timers.XXXXXX")
trap 'rm -rf "$work"' EXIT
patch -s -d "$work" -p1 -f -i "$patches/qemu-hvf-vcpu-clock-saver-logic.patch"
sed -n 's/^+//p' "$patches/qemu-hvf-vcpu-timers.patch" |
  awk '/^static void omacvm_vcpu_timers_on_time/ {on=1} on {print} on && /^}$/ {exit}' > "$work/timers.inc"
cc -std=c11 -Wall -Wextra -Werror -I"$work" -I"$work/include" "$here/test-vcpu-timers.c" -o "$work/t"
"$work/t"
