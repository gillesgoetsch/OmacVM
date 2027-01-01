#!/bin/bash
# Builds omacvm-mac-window in the VM (gcc, wayland-protocols, ffmpeg, pango).
#   build.sh OUTDIR
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
out=${1:?OUTDIR}
t=$(mktemp -d)
trap 'rm -rf -- "${t:?}"' EXIT
xml=$(pkg-config --variable=pkgdatadir wayland-protocols)
# cursor-shape names a type of tablet.
for p in stable/xdg-shell/xdg-shell stable/viewporter/viewporter stable/tablet/tablet-v2 \
  staging/fractional-scale/fractional-scale-v1 staging/cursor-shape/cursor-shape-v1; do
  wayland-scanner client-header "$xml/$p.xml" "$t/${p##*/}-client-protocol.h"
  wayland-scanner private-code "$xml/$p.xml" "$t/${p##*/}-protocol.c"
done
# shellcheck disable=SC2046
cc -O2 -Wall -Wextra -Werror -I"$t" -I"$here" -o "$out/omacvm-mac-window" "$here"/*.c "$t"/*-protocol.c \
  $(pkg-config --cflags --libs wayland-client xkbcommon libavcodec libavutil libswscale pangocairo) -lm
