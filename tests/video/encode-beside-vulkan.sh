#!/bin/bash
# encode-beside-vulkan.sh [--size 3344x2160] [--frames 300]
# The Mac's encoder gives every frame back while a Vulkan app draws: FFmpeg h264_vaapi
# (constant QP, as Omarchy's screen recording) in the guest, once alone and once with
# vkcube (Venus) running in the desktop session. Counts the frames FFmpeg got back
# empty ("Output buffer: 0 bytes") and the frames that decode. Before
# qemu-virtio-gpu-async-fence-rings.patch a Venus fence answered the encoder's fences
# early: most frames came back empty beside vkcube (none alone).
# Exit 0 when no frame is empty in both runs.
# VM: PORT (ssh, default 52296), KEY (~/.ssh/omacvm); a desktop session must run.
set -euo pipefail
SIZE=3344x2160; FRAMES=300
while [ $# -gt 0 ]; do case $1 in
  --size) SIZE=$2; shift 2;; --frames) FRAMES=$2; shift 2;; *) echo "unknown: $1"; exit 2;; esac; done
PORT=${PORT:-52296}; KEY=${KEY:-$HOME/.ssh/omacvm}
SSH=(ssh -i "$KEY" -p "$PORT" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no
     -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR root@127.0.0.1)
# shellcheck disable=SC2016  # expanded in the guest
"${SSH[@]}" "bash -s -- $SIZE $FRAMES" <<'GUEST'
set -uo pipefail
size=$1; frames=$2
u=$(sed -n 's/^OMACVM_USER=//p' /etc/omacvm/env | tr -d "'\""); R=/run/user/$(id -u "$u")
wl=$(cd "$R" && ls wayland-? 2>/dev/null | head -1)
[ -n "$wl" ] || { echo "FAIL no desktop session for $u"; exit 1; }
U() { runuser -u "$u" -- env XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$wl HOME=$(getent passwd "$u" | cut -d: -f6) "$@"; }
d=$(mktemp -d /var/tmp/encode-vk.XXXXXX); chmod 777 "$d"; trap 'pkill -u "$u" -x vkcube; rm -rf "$d"' EXIT
enc() {   # label
  U ffmpeg -nostdin -hide_banner -loglevel debug -vaapi_device /dev/dri/renderD128 \
    -f lavfi -i "testsrc2=size=$size:rate=60" -frames:v "$frames" -vf "format=nv12,hwupload" \
    -c:v h264_vaapi -qp 24 -y "$d/$1.mp4" > "$d/$1.log" 2>&1
  e=$(grep -c 'Output buffer: 0 bytes' "$d/$1.log")
  n=$(ffprobe -v error -count_frames -select_streams v:0 -show_entries stream=nb_read_frames \
      -of csv=p=0 "$d/$1.mp4" < /dev/null 2>/dev/null)
  echo "$1: $frames frames at $size, empty $e, decoded ${n:-0}"
  [ "$e" = 0 ] && [ "${n:-0}" = "$frames" ]
}
ok=0
enc alone || ok=1
U setsid -f vkcube > /dev/null 2>&1 < /dev/null; sleep 3
pgrep -u "$u" -x vkcube > /dev/null || { echo "FAIL vkcube did not start"; exit 1; }
enc beside-vkcube || ok=1
[ $ok = 0 ] && echo "ok   every frame came back" || echo "FAIL frames came back empty"
exit $ok
GUEST
