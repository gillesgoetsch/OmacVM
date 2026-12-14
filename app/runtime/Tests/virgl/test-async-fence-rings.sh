#!/bin/bash
# Fence reports and the commands they answer (qemu-virtio-gpu-async-fence-rings.patch):
# the matching code of virtio_gpu_virgl_async_fence_bh's loop, cut from SOURCE
# (the patched hw/display/virtio-gpu-virgl.c of the runtime build), runs in
# test-async-fence-rings.c. Without SOURCE: QEMU's loop as it was before the
# patch must fail the test, the patched one pass (both from the patch file).
#   test-async-fence-rings.sh [hw/display/virtio-gpu-virgl.c]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
patch_file="$here/../../patches/qemu-virtio-gpu-async-fence-rings.patch"
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-fence-rings.XXXXXX")
trap 'rm -rf "$work"' EXIT

# The loop's body: from the fence id test to the command's g_free.
cut_loop() {
  awk '/^static void virtio_gpu_virgl_async_fence_bh\(void \*opaque\)/ {fn=1}
       fn && /if \(cmd->cmd_hdr.fence_id > f->fence_id\) \{/ {on=1}
       on {print}
       on && /g_free\(cmd\);/ {exit}' "$1"
}
run() {   # SOURCE WANT(pass|fail) WHAT
  cut_loop "$1" > "$work/fence-loop.inc"
  [[ -s $work/fence-loop.inc ]] || { echo "FAIL $3: no fence loop found in $1"; exit 1; }
  cc -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter -I"$work" "$here/test-async-fence-rings.c" \
    -o "$work/t"
  if "$work/t" > "$work/out"; then got=pass; else got=fail; fi
  [[ $got == "$2" ]] || { cat "$work/out"; echo "FAIL $3: the test should $2"; exit 1; }
  echo "ok   $3 ($got, as it should)"
}

if (( $# )); then
  run "$1" pass "$(basename "$1"): fence reports answer only their own timeline"
  exit 0
fi
# The patch file's own hunk, before and after (no QEMU tree needed).
awk '/^@@/ {on=1; next} on' "$patch_file" > "$work/hunk"
{ echo 'static void virtio_gpu_virgl_async_fence_bh(void *opaque)'; sed -n 's/^[ -]//p' "$work/hunk"; } > "$work/before.c"
{ echo 'static void virtio_gpu_virgl_async_fence_bh(void *opaque)'; sed -n 's/^[ +]//p' "$work/hunk"; } > "$work/after.c"
# the hunk starts inside the loop: give the cut its start line back
for f in before after; do
  { echo 'static void virtio_gpu_virgl_async_fence_bh(void *opaque)'
    echo '            if (cmd->cmd_hdr.fence_id > f->fence_id) {'
    echo '                continue;'
    echo '            }'
    echo '            if (cmd->cmd_hdr.flags & VIRTIO_GPU_FLAG_INFO_RING_IDX) {'
    echo '                if (cmd->cmd_hdr.ring_idx != f->ring_idx) {'
    echo '                    continue;'
    echo '                }'
    tail -n +2 "$work/$f.c"; } > "$work/$f.full.c"
done
run "$work/before.full.c" fail "QEMU's loop before the patch answers a global fence from a Venus report"
run "$work/after.full.c" pass "the patched loop"
