#!/bin/bash
# The home disk (docs/adr/0077): a VM whose vm.env has HOME_GB (omacvm build
# --home-gb) gets data.img as a second NVMe disk in every start, and a VM
# without it starts exactly as before. vm-common.sh's QEMU arguments with a
# stand-in QEMU that writes them down, omacvm build's refusals, and omacvm
# check's "home disk" line (check.sh's home_disk_line, as it is). No VM,
# nothing of this Mac's setup touched.
#   src/tests/home-disk.sh
set -uo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
fail=0
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
expect() {   # WHAT WANT GOT
  if [[ $2 == "$3" ]]; then echo "ok   $1"; else printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; fail=1; fi
}

echo "== vm-common.sh: what QEMU gets"
# A fake app layout (runtime/bin/OmacVM, firmware, omacvm/src), as src/tests/proxy.sh.
A=$T/app; mkdir -p "$A/scripts" "$A/runtime/bin" "$A/firmware" "$A/omacvm"
cp "$R/app/scripts/vm-common.sh" "$A/scripts/"; ln -s "$R/src" "$A/omacvm/src"
touch "$A/firmware/edk2-aarch64-code.fd"
cat > "$A/runtime/bin/OmacVM" <<END
#!/bin/bash
printf '%s\n' "\$@" > "$T/qemu-args"
sleep 5
END
chmod +x "$A/runtime/bin/OmacVM"
V="$T/a,b"; mkdir -p "$V"   # a comma in the path: QEMU wants it twice
start() {   # [ENV=VALUE...]: vm_load + a start as update-vm.sh makes it; QEMU's arguments
  rm -f "$T/qemu-args"
  # shellcheck disable=SC2163  # "$@" is VAR=VALUE words
  ( export OMACVM_KEY=$T/key "$@"
    source "$A/scripts/vm-common.sh"
    vm_load "$V" >/dev/null
    qemu_headless update "${QEMU_UEFI[@]}" -drive "$DISK_OPT" -device nvme,serial=omacvm,drive=disk,bootindex=0 >/dev/null
    kill "$(cat "$PIDFILE")" 2>/dev/null ) 2>&1
  cat "$T/qemu-args" 2>/dev/null
}
env_file() { printf 'NAME=T\nCPUS=1\nMEM_MB=512\nDISK_GB=1\nSSH_PORT=1\nVM_USER=t\n%s' "${1:-}" > "$V/vm.env"; }
env_file; plain=$(start)
expect "no HOME_GB: the system disk is the last device, as before" \
  "-device nvme,serial=omacvm,drive=disk,bootindex=0" "$(tail -n 2 <<<"$plain" | paste -sd' ' -)"
expect "no HOME_GB: nothing of a home disk" "" "$(grep -E 'data\.img|omacvm-home' <<<"$plain")"
expect "HOME_GB only in the environment: not this VM's" "$plain" "$(start HOME_GB=8)"
G=$((1 << 30))
long() { rm -f "$1"; dd if=/dev/null of="$1" bs=1 seek="$2" 2>/dev/null; }   # a sparse file
long "$V/data.img" $((8 * G))
env_file $'HOME_GB=8\n'; home=$(start)
expect "HOME_GB=8: the same arguments, then the home disk" "$plain
-drive
if=none,id=home,file=$T/a,,b/data.img,format=raw,cache=writeback,discard=unmap
-device
nvme,serial=omacvm-home,drive=home,max_ioqpairs=2" "$home"
env_file $'HOME_GB=0\n'
expect "HOME_GB=0: no home disk, as without the line" "$plain" "$(start)"
env_file $'HOME_GB=big\n'
expect "HOME_GB that is no number: no start" "ERROR: HOME_GB in vm.env is not a number" "$(start)"
# data.img deleted or left behind when the folder was copied: every headless start (Update VM,
# omacvm apply, the move) says which file is missing, as the app does, and starts nothing.
env_file $'HOME_GB=8\n'; mv "$V/data.img" "$T/away.img"
expect "HOME_GB, but no data.img: no start, and it says what is missing" \
  "ERROR: T has a home disk, but data.img is missing in $V: put the file back, then start again" "$(start)"
mv "$T/away.img" "$V/data.img"
# A copy that stopped half way.
long "$V/data.img" $((8 * G - 4096))
expect "data.img shorter than HOME_GB: no start, and it says so" \
  "ERROR: T's home disk is cut short: data.img in $V is shorter than HOME_GB=8 in vm.env says: put the whole file back, then start again" "$(start)"
long "$V/data.img" $((9 * G))
expect "data.img longer (made larger, HOME_GB not written yet): it starts" "$home" "$(start)"
long "$T/other-drive.img" $((8 * G)); rm -f "$V/data.img"; ln -s "$T/other-drive.img" "$V/data.img"
expect "data.img a link to a whole one on another drive: it starts" "$home" "$(start)"
rm -f "$V/data.img"

echo "== vm-common.sh: the disks of a new VM (disks_create)"
make_disks() {   # vm.env's lines after the usual ones -> the disks' sizes in bytes, "-" for none
  env_file "$1"
  ( export OMACVM_KEY=$T/key
    source "$A/scripts/vm-common.sh"
    vm_load "$V" >/dev/null
    disks_create ) 2>&1
  for f in disk.img data.img; do printf '%s=%s ' "$f" "$(stat -f %z "$V/$f" 2>/dev/null || stat -c %s "$V/$f" 2>/dev/null || echo -)"; done
}
rm -f "$V/disk.img" "$V/data.img"
expect "no home disk: disk.img only" "disk.img=$G data.img=- " "$(make_disks "")"
expect "a home disk: data.img beside it" "disk.img=$G data.img=$((8 * G)) " "$(make_disks $'HOME_GB=8\n')"
expect "built again after a stop with another size: that size" "disk.img=$G data.img=$((2 * G)) " "$(make_disks $'HOME_GB=2\n')"
expect "built again after a stop without a home disk: the old data.img goes" "disk.img=$G data.img=- " "$(make_disks "")"
: > "$V/ready"; echo mine > "$V/data.img"
expect "a finished VM's data.img is never deleted" "disk.img=$G data.img=5 " "$(make_disks "")"
rm -f "$V/ready" "$V/data.img"

echo "== prebuilt-vm.sh with a home disk"
env_file $'HOME_GB=8\n'; rm -f "$V/disk.img"
cp "$R/app/scripts/prebuilt-vm.sh" "$A/scripts/"
got=$(OMACVM_KEY=$T/key OMACVM_CACHE=$T/cache OMACVM_PREBUILT_SOURCE=$T/no-image /bin/bash "$A/scripts/prebuilt-vm.sh" "$V" 2>&1 <<<pw)
expect "refused before anything is downloaded" \
  "ERROR: a ready made VM has no home disk (HOME_GB in vm.env): build it here, or without one" "$got"

echo "== the installer (base-install.sh)"
expect "create-vm.sh tells the installer about the home disk" 1 \
  "$(grep -F -A1 'OMA_HOME_DISK=%q\n' "$R/app/scripts/create-vm.sh" | grep -cF '"${kb_variant:-}" "${HOME_GB:+1}" |')"
for f in home_disk home_fstab; do awk -v f="$f() {" '$0 == f {on=1} on {print} on && /^}$/ {exit}' "$R/src/vm/base-install.sh"; done > "$T/inst.sh"
if [[ $(grep -c '^home_.*() {$' "$T/inst.sh") == 2 ]] && bash -n "$T/inst.sh"; then
  # shellcheck source=/dev/null
  inst() { ( set -euo pipefail; die() { echo "ERROR: $*"; exit 1; }; lsblk() { cat "$T/lsblk"; }; source "$T/inst.sh"; "$@" ) 2>&1; }
  printf '/dev/vda\n/dev/nvme1n1 omacvm\n/dev/nvme0n1 omacvm-home\n' > "$T/lsblk"
  expect "the home disk by its serial, whatever its number" /dev/nvme0n1 "$(inst home_disk 1)"
  printf '/dev/vda\n/dev/nvme0n1 omacvm\n' > "$T/lsblk"
  expect "no home disk asked for: none, no word" 0 "$(inst home_disk ""; echo $?)"
  expect "asked for, not there: the install stops" \
    "ERROR: this VM was to get a home disk, but the live system sees none (serial omacvm-home) 1" "$(inst home_disk 1 | tr '\n' ' ')$(inst home_disk 1 >/dev/null; echo $?)"
  printf '# /dev/nvme0n1p2\nUUID=1-2\t/         \tbtrfs     \trw,noatime,subvol=/@\t0 0\n\n# /dev/nvme1n1 LABEL=omacvm-home\nUUID=3-4\t/home     \txfs       \trw,noatime,attr2,inode64\t0 2\n' > "$T/fstab"
  sed '$d' "$T/fstab" > "$T/fstab.want"; printf 'LABEL=omacvm-home\t/home\txfs\tnoatime,x-systemd.growfs\t0 0\n' >> "$T/fstab.want"
  inst home_fstab "$T/fstab" "$(sed -n 's/^HOME_OPT=//p' "$R/src/vm/base-install.sh")"
  expect "fstab: the home by its label, every other line kept" "$(cat "$T/fstab.want")" "$(cat "$T/fstab")"
  printf 'UUID=1-2 / btrfs rw 0 0\nUUID=1-2 /home btrfs rw,subvol=/@home 0 0\n' > "$T/fstab"; cp "$T/fstab" "$T/fstab.want"
  inst home_fstab "$T/fstab" noatime; rc=$?
  expect "fstab without an xfs /home: exit 1, the file as it was" "1 $(cat "$T/fstab.want")" "$rc $(cat "$T/fstab")"
else
  echo "FAIL base-install.sh has no home_disk and home_fstab, or they do not parse"; fail=1
fi

echo "== omacvm build --home-gb"
if [[ $(uname -s) == Darwin ]]; then
  out=$("$R/omacvm" build --plan --json --home-gb 0 2>&1); rc=$?
  expect "--home-gb 0: usage" "2 omacvm build: --home-gb: the home disk's size in GB" "$rc $out"
  out=$("$R/omacvm" build --plan --json --home-gb 64 --prebuilt 2>&1); rc=$?
  expect "--home-gb with --prebuilt: usage" "2 omacvm build: --home-gb needs --build: a prebuilt VM has its home on its system disk" "$rc $out"
else
  echo "skip omacvm build runs on macOS"
fi

echo "== omacvm check's \"home disk\" line"
awk '/^home_disk_line\(\) \{/ {on=1} on {print} on && /^}$/ {exit}' "$R/src/guest/check.sh" > "$T/fn.sh"
if grep -q '^home_disk_line()' "$T/fn.sh" && bash -n "$T/fn.sh"; then
  # shellcheck source=/dev/null
  source "$T/fn.sh"
  expect "/home on the disk, xfs, discard: ok" "ok	/home on xfs on nvme1n1 (data.img), 187.5 of 200.0 GiB free; discard" \
    "$(home_disk_line /dev/nvme1n1 /dev/nvme1n1 xfs rw,noatime,attr2,discard,inode64 1 $((375 * G / 2)) $((200 * G)))"
  expect "the disk attached, /home elsewhere: fail, says which line mounts it" \
    "fail	the home disk (nvme1n1) is attached, but /home is on /dev/nvme0n1p2[/@home] (btrfs): /etc/fstab has to mount it (LABEL=omacvm-home /home xfs noatime,x-systemd.growfs 0 0)" \
    "$(home_disk_line /dev/nvme1n1 '/dev/nvme0n1p2[/@home]' btrfs rw,noatime 1 0 0)"
  expect "xfs that stopped after an error: fail" fail "$(home_disk_line /dev/nvme1n1 /dev/nvme1n1 xfs rw,noatime,discard "" 1 1 | cut -f1)"
  expect "mounted without discard, fstrim.timer on: ok" "ok	/home on xfs on nvme1n1 (data.img), 9.0 of 64.0 GiB free; weekly trim" \
    "$(home_disk_line /dev/nvme1n1 /dev/nvme1n1 xfs rw,noatime 1 $((9 * G)) $((64 * G)) 1)"
  expect "mounted without discard, fstrim.timer off: warn, says how to turn it on" \
    "warn	/home on xfs on nvme1n1, mounted without discard, and fstrim.timer is off: what is deleted there keeps its space on the Mac (systemctl enable --now fstrim.timer)" \
    "$(home_disk_line /dev/nvme1n1 /dev/nvme1n1 xfs rw,noatime 1 $((9 * G)) $((64 * G)))"
  room="make it larger (VM window, Home disk › Change… with the VM shut down), or delete files in your home"
  expect "nearly full: warn, with the way out" "warn	only 4.9 of 64.0 GiB free on the home disk (nvme1n1): $room" \
    "$(home_disk_line /dev/nvme1n1 /dev/nvme1n1 xfs rw,noatime,discard 1 $((49 * G / 10)) $((64 * G)))"
  expect "full: warn" "warn	only 0.0 of 64.0 GiB free on the home disk (nvme1n1): $room" \
    "$(home_disk_line /dev/nvme1n1 /dev/nvme1n1 xfs rw,noatime,discard 1 0 $((64 * G)))"
  expect "5 GiB free: ok" ok "$(home_disk_line /dev/nvme1n1 /dev/nvme1n1 xfs rw,noatime,discard 1 $((5 * G)) $((64 * G)) | cut -f1)"
else
  echo "FAIL check.sh has no home_disk_line, or it does not parse"; fail=1
fi

if (( fail )); then echo "FAILED"; else echo "all passed"; fi
exit "$fail"
