#!/bin/bash
# omacvm check's "Graphics driver" line (src/guest/check.sh, driver_line) on
# the status lines of omacvm-virtio-gpu-build itself, in a made-up file system:
# a build that failed or left a patch out warns with the reason, also when no
# switch asked for the driver. The function is taken from check.sh as it is.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
check="$here/../guest/check.sh"
build="$here/../app/guest/virtio-gpu/omacvm-virtio-gpu-build"
T=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-driver-check.XXXXXX")
trap 'rm -rf "$T"' EXIT
awk '/^driver_line\(\) \{/ {on=1} on {print} on && /^}$/ {exit}' "$check" > "$T/fn.sh"
[[ -s $T/fn.sh ]] || { echo "FAIL: no driver_line in check.sh"; exit 1; }
# shellcheck disable=SC1091
source "$T/fn.sh"
K=7.5.1-1-aarch64-ARCH
d=$T/usr/local/lib/omacvm/virtio-gpu/$K
mkdir -p "$T/bin" "$d" "$T/run/omacvm" "$T/lib/modules/$K/kernel" "$T/lib/modules/$K/build"
printf '#!/bin/bash\necho %s\n' "$K" > "$T/bin/uname"
command -v sha256sum >/dev/null || printf '#!/bin/bash\nexec shasum -a 256 "$@"\n' > "$T/bin/sha256sum"
chmod +x "$T/bin"/*
export PATH=$T/bin:$PATH OMACVM_VIRTIO_GPU_TEST_ROOT=$T
built() { : > "$d/virtio-gpu.ko"; echo "$(printf '' | sha256sum | cut -d' ' -f1) $K" > "$d/stamp"; }   # no patches there: the sum of nothing
fail=0
expect() {   # what, the loader's word, want status, want text in the detail
  local got; echo "$2" > "$T/run/omacvm/virtio-gpu"
  got=$(driver_line "$("$build" --status)")
  if [[ ${got%%$'\t'*} == "$3" && $got == *"$4"* ]]; then echo "ok   $1"
  else echo "FAIL $1: got '$got', want '$3' with '$4'"; fail=1; fi
}
expect "not built yet: skip" "stock not built for $K" skip "not built yet"
echo "omacvm-virtio-gpu: no build: deep_color does not apply to 7.5.1" > "$d/error"
expect "a kernel the patches do not fit: warn, nothing asked" "stock not built for $K" warn "deep_color does not apply to 7.5.1"
rm "$d/error"; built
expect "built, nothing asked: ok" "stock not asked for this start" ok "built for $K"
expect "built, loaded: ok" "omacvm cursor_plane=1" ok "this start: omacvm cursor_plane=1"
echo "cursor_plane: cursor_plane does not apply to 7.5.1" > "$d/without"
expect "a patch left out: warn with its name" "omacvm without cursor_plane" warn "without cursor_plane: cursor_plane does not apply"
rm "$d/without"; echo "older patches" > "$d/stamp"
expect "built from older patches: skip" "stock stamp out of date" skip "out of date"
rm -r "$T/lib/modules/$K/build"
expect "no kernel headers: skip" "stock stamp out of date" skip "no kernel headers"
got=$(driver_line "")
[[ $got == skip* ]] && echo "ok   no builder in the VM: skip" || { echo "FAIL no builder: got '$got'"; fail=1; }
grep -q 'warn "Graphics driver"' "$check" || { echo "FAIL: check.sh has no \"Graphics driver\" line"; fail=1; }
(( fail == 0 )) && echo "driver-check: all passed"
exit $fail
