#!/bin/bash
# vulkan-virtio.sh (as root, in an OmacVM.app VM): Vulkan through Venus on a
# stock Omarchy. When the app's Vulkan switch is on, the Mac sizes GPU memory
# in its 16 KiB pages (virtio-gpu blob alignment). Arch Linux ARM's Mesa 26.2.3
# Venus driver does not, the guest kernel refuses its first blob and every
# Vulkan app fails with "vkCreateInstance failed with ERROR_OUT_OF_HOST_MEMORY".
# Mesa 26.2.4 does. Chrome's WebGPU also needs shared (OPAQUE_FD) semaphores,
# which Venus lacks upstream. This builds Mesa 26.2.4's Venus driver with that
# patch (PKGBUILD here, Venus only, a few minutes) as omacvm-vulkan-virtio
# (it provides and replaces the distro's vulkan-virtio) and installs it with
# pacman, as installed on purpose. A package of its own name is in no repo,
# so no update replaces it (Omarchy 4.5's snapshot had an older Mesa than
# Arch Linux ARM, and its updates remove orphans); it is built again when
# its libraries go missing. Before 3.4.0 the build was named vulkan-virtio
# (a version with "omacvm" in it): built again under the new name. OpenGL
# stays on the distro's Mesa.
#   vulkan-virtio.sh            install it if this VM needs it (silent when Vulkan is off)
#   vulkan-virtio.sh --want     install it also before the VM has Vulkan (omacvm apply,
#                               when the VM's Graphics setting gives it Vulkan here)
#   vulkan-virtio.sh --ready    exit 0 if the VM has a Venus driver for 16 KiB pages
#                               that loads (this package from 26.2.4 on, or OmacVM's Mesa)
#   vulkan-virtio.sh --status   one line: STATE DETAIL, STATE one of
#                               ok | needed (no Vulkan without the build) |
#                               update (Vulkan works; the build adds WebGPU in Chrome) |
#                               no-venus | no-pages (nothing to do)
# Exit: 0 done (or nothing to do), 1 not built (one line why), 2 usage,
# 3 not built: the system update went through but the desktop's graphics
# would not start (do not restart the VM), 4 not built: the build tools need
# a full system update first. With OMACVM_SYSTEM_UPDATE_OK=1 (omacvm graphics,
# after asking) it runs that update (guest/system-update) and builds; never
# from omacvm apply or the boot timer.
# Tests: OMACVM_VENUS_PROBE replaces the probe's output ("venus=1 blob_alignment=16384"),
# OMACVM_VENUS_LIB the driver whose libraries are checked.
set -euo pipefail
cd "$(dirname "$0")"
# Packages only through guest/pkg-add: never an update of one the VM has.
PKG_ADD=${OMACVM_PKG_ADD:-$PWD/../../../guest/pkg-add}
SYSTEM_UPDATE=${OMACVM_SYSTEM_UPDATE:-$PWD/../../../guest/system-update}
FIXED=1:26.2.4                       # the first Venus driver that honours blob alignment
# This PKGBUILD's version (1:26.2.4.omacvm2): blob alignment, WebGPU's semaphores, Mesa's TLS fix.
OURS=$(bash -c 'source ./PKGBUILD && echo "$epoch:$pkgver"')
LIB=${OMACVM_VENUS_LIB:-/usr/lib/libvulkan_virtio.so}
LOG=/var/log/omacvm-vulkan-virtio.log
PKG=omacvm-vulkan-virtio
# The installed Venus driver's version: ours, else the distro's.
installed() {
  local v
  v=$(pacman -Q "$PKG" 2>/dev/null | awk '{ print $2 }') || v=""
  [[ -n $v ]] || v=$(pacman -Q vulkan-virtio 2>/dev/null | awk '{ print $2 }') || v=""
  echo "$v"
}
# OmacVM's build under the distro's name (3.3 and older): an update replaces it.
old_name() { [[ -z $(pacman -Q "$PKG" 2>/dev/null) && $(pacman -Q vulkan-virtio 2>/dev/null) == *omacvm* ]]; }

ldd_missing() {   # [LIB]
  local lib=${1-$LIB}
  [[ -e $lib ]] && command -v ldd >/dev/null && grep -q 'not found' <<<"$(ldd "$lib" 2>/dev/null)"
}
# The installed driver is ours or newer. A distro update can leave ours
# without a library it links (a new soname): then it counts as missing.
current() {   # VERSION
  [[ -n $1 ]] && (( $(vercmp "$1" "$OURS") >= 0 )) || return 1
  ! old_name || return 1
  ! ldd_missing
}
# Our build is due: no driver, an older one, or ours with libraries missing
# (never over a newer distro Mesa: that is pacman's to fix).
due() {   # VERSION
  current "$1" && return 1
  [[ -z $1 || $1 == *omacvm* ]] && return 0
  (( $(vercmp "$1" "$OURS") < 0 ))
}
# Ours has the semaphores; a newer distro Mesa (no "omacvm" in it) does not.
webgpu() {
  if [[ $1 != *omacvm* ]]; then echo ", no shared semaphores for WebGPU in Chrome (OmacVM's next build adds them)"; fi
}

status() {
  local p venus align have
  p=${OMACVM_VENUS_PROBE:-$(python3 ./venus-probe.py 2>/dev/null || echo "venus=0 blob_alignment=0")}
  venus=$(sed -n 's/.*venus=\([0-9]*\).*/\1/p' <<<"$p"); align=$(sed -n 's/.*blob_alignment=\([0-9]*\).*/\1/p' <<<"$p")
  have=$(installed)
  if [[ ${venus:-0} != 1 ]]; then
    echo "no-venus Vulkan is off in OmacVM.app for this VM${have:+ (vulkan-virtio $have)}"
  elif (( ${align:-0} <= 4096 )); then
    echo "no-pages the GPU needs no page alignment here${have:+ (vulkan-virtio $have)}"
  elif current "$have"; then
    echo "ok vulkan-virtio $have sizes GPU memory to ${align}-byte pages$(webgpu "$have")"
  elif old_name && ! ldd_missing; then
    echo "update vulkan-virtio $have: OmacVM's build gets a name of its own ($PKG), so no update replaces it"
  elif [[ -n $have ]] && (( $(vercmp "$have" "$OURS") >= 0 )); then
    # Libraries missing: ours is rebuilt; the distro's own (newer) is pacman's.
    if [[ $have == *omacvm* ]]; then echo "needed vulkan-virtio $have cannot load its libraries (after a distro update): rebuilt"
    else echo "ok vulkan-virtio $have (the distro's), but it misses libraries: pacman -Syu"; fi
  elif [[ -n $have ]] && (( $(vercmp "$have" "$FIXED") >= 0 )); then
    if [[ $have == *omacvm* ]]; then echo "update vulkan-virtio $have: OmacVM's ${OURS#*:} has newer fixes"
    else echo "update vulkan-virtio $have sizes GPU memory to ${align}-byte pages; ${OURS#*:} adds WebGPU in Chrome"; fi
  else
    echo "needed vulkan-virtio ${have:-not installed} cannot size GPU memory to ${align}-byte pages (needs ${FIXED#*:})"
  fi
}

# The VM's Venus driver sizes GPU memory to 16 KiB pages (with or without the
# Venus device now) and finds its libraries: the Mac's Automatic Graphics and the
# browsers' switches (browser.sh) wait for this.
ready() {
  local have icd=${OMACVM_MESA_ICD:-/etc/vulkan/icd.d/omacvm_venus_icd.json}
  if [[ -f $icd ]]; then
    ! ldd_missing "$(sed -n 's/.*"library_path" *: *"\([^"]*\)".*/\1/p' "$icd")"; return
  fi
  have=$(installed)
  [[ -n $have ]] && (( $(vercmp "$have" "$FIXED") >= 0 )) && ! ldd_missing
}

case ${1:-} in
  --status) status; exit 0 ;;
  --ready) ready; exit ;;
  --want|"") ;;
  *) echo "usage: vulkan-virtio.sh [--want | --ready | --status]" >&2; exit 2 ;;
esac
s=$(status)
have=$(installed)
case ${s%% *} in
  needed) ;;
  # OmacVM's Mesa (the vulkan feature) has the semaphores itself.
  update) [[ ! -f ${OMACVM_MESA_ICD:-/etc/vulkan/icd.d/omacvm_venus_icd.json} ]] || exit 0 ;;
  ok) echo "Vulkan (Venus): ${s#* }"; exit 0 ;;
  # No Venus device yet: with --want (Graphics Vulkan) build it ahead.
  *) [[ ${1:-} == --want ]] && due "$have" &&
       ! [[ -f ${OMACVM_MESA_ICD:-/etc/vulkan/icd.d/omacvm_venus_icd.json} ]] || exit 0 ;;
esac
(( EUID == 0 )) || { echo "vulkan-virtio.sh: run as root" >&2; exit 1; }

# From the boot timer (OMACVM_VENUS_BOOT): the unit does not wait for the
# network or for the user's own pacman, so this does, for a while.
if [[ -n ${OMACVM_VENUS_BOOT:-} ]]; then
  for _ in $(seq 60); do getent hosts archive.mesa3d.org >/dev/null && break; sleep 5; done
  for _ in $(seq 120); do [[ -e /var/lib/pacman/db.lck ]] || break; sleep 5; done
  [[ -e /var/lib/pacman/db.lck ]] && { echo "Vulkan (Venus): pacman is busy, trying again at the next boot"; exit 0; }
fi
# A move to Omarchy 4.5 stopped before its package switch was done: no
# build now, its install would change packages (guest/omarchy-move.sh pending).
if why=$("$PWD/../../../guest/omarchy-move.sh" pending 2>/dev/null); then
  echo "Vulkan (Venus): not built now: $why"; exit 0
fi
echo "Vulkan (Venus): building Mesa's vulkan-virtio ${OURS#*:} (a few minutes, log $LOG)"
# Build tools this VM lacks are added for the build and removed after.
deps=(base-devel) rdeps=()
while IFS= read -r d; do rdeps+=("$d"); done < <(bash -c 'source ./PKGBUILD; printf "%s\n" "${depends[@]}"')
while IFS= read -r d; do deps+=("$d"); done < <(bash -c 'source ./PKGBUILD; printf "%s\n" "${makedepends[@]}"')
deps+=("${rdeps[@]}")
missing=$(pacman -T "${deps[@]}" || true)
tools=""                             # what this run installed (removed again at the end)
B=$(mktemp -d /var/tmp/omacvm-vulkan-virtio.XXXXXX)
cleanup() {
  local rm=$tools
  # The driver's own dependencies (vulkan-mesa-implicit-layers) stay with it:
  # pacman refuses the whole -Rns otherwise.
  if [[ -n $rm && -n $(installed) ]]; then
    rm=$(grep -vxF -f <(printf '%s\n' "${rdeps[@]}") <<<"$rm" || true)
  fi
  rm -rf "$B"
  if [[ -n $rm ]]; then
    # shellcheck disable=SC2086 # one package per word
    pacman -Rns --noconfirm $rm >>"$LOG" 2>&1 || echo "Vulkan (Venus): build tools left installed (pacman -Rns did not take them all)"
  fi
}
trap cleanup EXIT
fail() { echo "Vulkan (Venus): $1 (OpenGL is unaffected; details in $LOG)" >&2; exit 1; }
: > "$LOG"
# Never a partial upgrade: when the package lists are newer than the system,
# installing a build tool can pull newer versions of installed packages (a
# newer libdrm or LLVM under the old Mesa ends in a black desktop). Then
# pkg-add installs nothing and exits 3: the VM needs a full update first.
add_tools() {   # pkg-add's status; its line in $B/pkg-add.err
  [[ -n $missing ]] || return 0
  # shellcheck disable=SC2086 # one package per word
  "$PKG_ADD" --asdeps $missing 2>"$B/pkg-add.err" || return
  tools=$missing
}
rc=0; add_tools || rc=$?
# A prebuilt VM a day or more after its image: its package list is older
# than the mirrors (they 404), or the tools need newer versions of what the
# VM has.
if (( rc == 3 )) && [[ -z ${OMACVM_SYSTEM_UPDATE_OK:-} ]]; then
  cat "$B/pkg-add.err" >&2
  echo "Vulkan (Venus): not built: the VM's system needs a full update first (OpenGL is unaffected)" >&2
  exit 4
fi
if (( rc == 3 )); then
  echo "Vulkan (Venus): the build tools need a newer system than the VM has (Arch Linux ARM moved on): updating the whole system first"
  urc=0; "$SYSTEM_UPDATE" || urc=$?
  # 2: updated, but the desktop's graphics would not start (system-update said why).
  if (( urc == 2 )); then
    echo "Vulkan (Venus): not built: the system is updated, but its graphics need fixing first: do not restart the VM" >&2
    exit 3
  fi
  (( urc == 0 )) || fail "not built: the VM's system update did not go through (see above)"
  # The update can bring a driver that needs no build (a newer Mesa).
  have=$(installed)
  if current "$have"; then
    echo "Vulkan (Venus): the update brought vulkan-virtio $have, nothing to build"
    exit 0
  fi
  echo "Vulkan (Venus): system updated; building Mesa's vulkan-virtio ${OURS#*:} now"
  missing=$(pacman -T "${deps[@]}" || true)
  rc=0; add_tools || rc=$?
  if (( rc )); then
    # Not pkg-add's "omarchy update, then Update VM": that just ran.
    cat "$B/pkg-add.err" >>"$LOG"
    fail "the build tools are not installed even after the update (the mirrors may be behind: try again in a few hours)"
  fi
fi
if (( rc )); then
  cat "$B/pkg-add.err" >&2
  fail "the build tools are not installed"
fi
install -m644 PKGBUILD patches/mesa-venus-opaque-fd-semaphores.patch patches/mesa-venus-tls-after-unload.patch "$B/"
chown -R nobody: "$B"
# makepkg refuses root: build as nobody (it downloads and checks the sha256 itself).
( cd "$B" && runuser -u nobody -- env HOME="$B" PKGDEST="$B" BUILDDIR="$B/build" SRCDEST="$B" LOGDEST="$B" PACKAGER="OmacVM <omacvm@users.noreply.github.com>" \
    makepkg --nodeps --noconfirm --noprogressbar ) >>"$LOG" 2>&1 || fail "the build failed"
pkg=""
# name-epoch:pkgver-pkgrel-arch
for f in "$B"/"$PKG"-"$OURS"-*-aarch64.pkg.tar.*; do [[ -f $f ]] && pkg=$f; done
[[ -n $pkg ]] || fail "the build made no package"
# Installed on purpose (an orphan step never takes it); --ask 4: yes to
# removing the distro's vulkan-virtio (or OmacVM's older build of that name).
pacman -U --noconfirm --ask 4 --asexplicit "$pkg" >>"$LOG" 2>&1 || fail "pacman could not install $(basename "$pkg")"
s=$(status)
if [[ ${s%% *} == no-venus || ${s%% *} == no-pages ]]; then
  current "$(installed)" || fail "installed, but it is not ${OURS#*:} or newer"
  echo "Vulkan (Venus): $PKG $(installed) ready for the VM's next start"
  exit 0
fi
[[ ${s%% *} == ok ]] || fail "installed, but: ${s#* }"
echo "Vulkan (Venus): ${s#* } (restart Vulkan apps)"
