# Shared by the VM scripts (sourced). Finds the runtime, loads a VM's settings,
# runs QEMU without a window and talks to the VM over SSH.

log() { printf '==> %s\n' "$*"; }
# QEMU option values split at commas; a comma in a value is written twice.
qe() { printf '%s' "${1//,/,,}"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Where things are: inside the app (Contents/Resources) or in the source tree
# (app/ of the omacvm repo, OmacVM's VM side in ../src).
_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
if [[ -d $_root/runtime/.build/qemu-gpu-runtime ]]; then
  QEMU=$_root/runtime/.build/qemu-gpu-runtime/bin/qemu-system-aarch64
  ZSTD=$_root/runtime/.build/qemu-gpu-runtime/bin/zstd
  FIRMWARE=$_root/runtime/.build/firmware/edk2-aarch64-code.fd
  OMACVM_SRC=$(cd "$_root/.." && pwd)/src
else
  QEMU=$_root/runtime/bin/OmacVM
  ZSTD=$_root/runtime/bin/zstd
  FIRMWARE=$_root/firmware/edk2-aarch64-code.fd
  OMACVM_SRC=$_root/omacvm/src
fi
[[ -x $QEMU && -f $FIRMWARE && -d $OMACVM_SRC ]] || die "the app is incomplete (QEMU, firmware or OmacVM missing under $_root)"
# python3 without Xcode's Command Line Tools: the app's own (src/lib/tools.sh).
source "$OMACVM_SRC/lib/tools.sh"
tools_path
# downloads_dir ROOT: where builds of VMs in the VMs folder ROOT keep their
# downloads: ~/Library/Caches/omacvm when ROOT is on the home folder's drive,
# else ROOT/.downloads, so VMs on another drive leave the Mac's disk alone.
# The app's Storage.downloadsFolder has the same rule (src/tests/app-storage.sh).
# -L: a linked VMs folder counts where it points, as in the app.
downloads_dir() {
  local a=$1
  until [[ -e $a || $a == / ]]; do a=$(dirname "$a"); done
  if [[ $(stat -L -f %d "$a") == "$(stat -L -f %d "$HOME")" ]]; then echo "$HOME/Library/Caches/omacvm"
  else echo "${1%/}/.downloads"; fi
}

# Downloads (try-omarchy, prebuilt VMs): OMACVM_CACHE (the app passes it), else
# those of the VMs folder OMACVM_VMS_ROOT (omacvm build passes it), else the
# Mac's. Made only by builds and lookups (cache_ready).
if [[ -n ${OMACVM_CACHE:-} ]]; then CACHE=$OMACVM_CACHE
elif [[ -n ${OMACVM_VMS_ROOT:-} ]]; then CACHE=$(downloads_dir "$OMACVM_VMS_ROOT")
else CACHE=$HOME/Library/Caches/omacvm; fi

# cache_ready: makes CACHE. Time Machine leaves it out, each time: a lookup may
# have made it first (~/Library/Caches is left out anyway).
cache_ready() {
  mkdir -p "$CACHE" || return 1
  tmutil addexclusion "$CACHE" >/dev/null 2>&1 || true
}
KEY=${OMACVM_KEY:-$HOME/.ssh/omacvm}
source "$OMACVM_SRC/vm/live/release.sh"
# A script of "OmacVM Test" (or a lane's copy) run by hand (apply-vm.sh from a
# shell) is the test identity too, not only when the app sets
# OMACVM_TEST_IDENTITY: else its apply installs the normal Bridge next to the
# test one, and that Bridge takes the test VM's media keys (MacBook Air, 2026-10-06).
source "$OMACVM_SRC/lib/identity.sh"
app_test_identity "$_root/.."
# The Mac's 127.0.0.1 ports the VM may reach as 10.0.2.2: Omanotch, Gestures, Bridge.
# OMACVM_HOST_PORTS= (empty): none (image builds and test VMs leave the Mac's helpers alone).
# The test identity (OMACVM_TEST_IDENTITY=1, from "OmacVM Test"): its own Gestures and
# Bridge on 47930/47931 (libslirp maps the guest's ports); Omanotch on 47911, where
# only a test Omanotch listens, never the installed one.
if [[ ${OMACVM_TEST_IDENTITY:-} == 1 ]]; then HOST_PORTS=${OMACVM_HOST_PORTS-47811>47911,47830>47930,47831>47931}
else HOST_PORTS=${OMACVM_HOST_PORTS-47811,47830,47831}; fi
source "$OMACVM_SRC/lib/proxy.sh"
proxy_none

# proxy_setup: the Mac's proxy (src/lib/proxy.sh) for this build; the ports of
# one on the Mac's 127.0.0.1 join HOST_PORTS (the VM's 10.0.2.2:PORT is then
# the Mac's 127.0.0.1:PORT). Image builds take nothing of this Mac.
proxy_setup() {
  [[ ${OMACVM_CREATE_IMAGE:-} == 1 ]] && return 0
  proxy_detect
  [[ -z $PROXY_NOTE ]] || log "proxy: $PROXY_NOTE"
  local p; p=$(proxy_ports)
  [[ -z $p ]] || HOST_PORTS=${HOST_PORTS:+$HOST_PORTS,}$p
  [[ -z $(proxy_summary) ]] || log "proxy: $(proxy_summary)"
}

# proxy_to_vm: the proxy variables into the live system's /root/omacvm-proxy.env
# (base-install.sh uses them and keeps them in the new system); nothing without a proxy.
proxy_to_vm() {
  local e; e=$(proxy_guest_env 10.0.2.2)
  [[ -n $e ]] || return 0
  printf '%s\n' "$e" | vssh "umask 022; cat > /root/omacvm-proxy.env"
}

vm_load() {
  VM_DIR=$(cd "$1" && pwd)
  [[ -f $VM_DIR/vm.env ]] || die "no vm.env in $VM_DIR"
  HOME_GB=   # only vm.env says a VM has a home disk
  source "$VM_DIR/vm.env"
  : "${NAME:?}" "${CPUS:?}" "${MEM_MB:?}" "${DISK_GB:?}" "${SSH_PORT:?}" "${VM_USER:?}"
  # A VM from a bigger Mac: the app's size for this run (VMConfig.forThisMac); vm.env stays.
  [[ ${OMACVM_START_CPUS:-} =~ ^[1-9][0-9]{0,3}$ ]] && CPUS=$OMACVM_START_CPUS
  [[ ${OMACVM_START_MEM_MB:-} =~ ^[1-9][0-9]{3,6}$ ]] && MEM_MB=$OMACVM_START_MEM_MB
  LOG=$VM_DIR/logs; mkdir -p "$LOG"
  RUN_DIR=$(getconf DARWIN_USER_TEMP_DIR)omacvm
  mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR"
  VM_ID=$(printf '%s' "$VM_DIR" | shasum | cut -c1-8)
  QMP=$RUN_DIR/$VM_ID.qmp          # short: Unix socket paths stop at 104 bytes
  PIDFILE=$RUN_DIR/$VM_ID.pid
  QEMU_UEFI=(-drive "if=pflash,format=raw,readonly=on,file=$(qe "$FIRMWARE")"
             -drive "if=pflash,format=raw,file=$(qe "$VM_DIR/efi-vars.fd")")
  DISK_OPT="if=none,id=disk,file=$(qe "$VM_DIR/disk.img"),format=raw,cache=writeback,discard=unmap"
  # The home disk (HOME_GB, from omacvm build --home-gb; docs/adr/0077):
  # data.img with the same options, in every start (qemu_headless), never a
  # boot device. The VM finds it by its serial and has /home on it. 2 queues at most: each takes
  # an interrupt, and with one per vCPU the graphics card got none of its own from 16 vCPUs on.
  HOME_DISK=()
  [[ -z $HOME_GB || $HOME_GB =~ ^[0-9]{1,5}$ ]] || die "HOME_GB in vm.env is not a number"
  [[ $HOME_GB =~ [1-9] ]] || HOME_GB=   # 0, as someone may write "none"
  if [[ -n $HOME_GB ]]; then
    HOME_DISK=(-drive "if=none,id=home,file=$(qe "$VM_DIR/data.img"),format=raw,cache=writeback,discard=unmap"
               -device nvme,serial=omacvm-home,drive=home,max_ioqpairs=2)
  fi
  if [[ ! -f $KEY ]]; then
    mkdir -p "$(dirname "$KEY")"; chmod 700 "$(dirname "$KEY")"
    ssh-keygen -t ed25519 -N "" -C omacvm -f "$KEY" -q
  fi
  # The VM folder's own key (app_ssh_key in src/lib/app.sh): apply puts it
  # into the VM, and vssh offers it first, so a VM copied from another Mac
  # is reached here too.
  VM_KEY=$VM_DIR/ssh-key
  # A missing .pub comes from the key, which the VM may know (app_ssh_key).
  if [[ -f $VM_KEY && ! -f $VM_KEY.pub ]]; then
    chmod 600 "$VM_KEY"; ssh-keygen -y -f "$VM_KEY" > "$VM_KEY.pub" 2>/dev/null < /dev/null || rm -f "$VM_KEY.pub"
  fi
  if [[ ! -f $VM_KEY || ! -s $VM_KEY.pub ]]; then
    rm -f "$VM_KEY" "$VM_KEY.pub"
    (umask 077; ssh-keygen -t ed25519 -N "" -C omacvm-vm -f "$VM_KEY" -q)
    # A finished VM does not know a new key yet (the app adds it in the VM).
    [[ ! -e $VM_DIR/ready ]] || log "this VM folder had no SSH key: made a new one, OmacVM adds it in the VM"
  fi
}

# What a build runs on the Mac besides the app's own programs: python3 (the
# prebuilt image's manifest, the password hash, apply). OmacVM.app carries one
# and its Mac helpers ready made (src/lib/tools.sh, src/lib/helpers.sh), so a
# Mac without Xcode's Command Line Tools builds too; a source tree takes them
# from the Command Line Tools.
tools_ok() {
  tools_python >/dev/null ||
    die "no python3 here: this OmacVM.app is incomplete (Contents/Resources/python); with Xcode's Command Line Tools (xcode-select --install) a source tree works"
}

# Grow (or create) a sparse file to SIZE bytes.
truncate_file() { dd if=/dev/null of="$1" bs=1 seek="$2" 2>/dev/null; }

# disks_create: a new VM's disks, sparse. disk.img stays as a build that
# stopped left it (the installer partitions it anew). The home disk gets the
# size asked for (its file system is made new too); without one, the data.img
# of a stopped build that had one goes, else it would lie in the VM's folder
# for good. Never a finished VM's.
disks_create() {
  [[ -f $VM_DIR/disk.img ]] || truncate_file "$VM_DIR/disk.img" $((DISK_GB * 1024 * 1024 * 1024))
  if [[ -n $HOME_GB ]]; then
    truncate_file "$VM_DIR/data.img" $((10#$HOME_GB * 1024 * 1024 * 1024)) ||
      die "could not make the home disk ($HOME_GB GB) in $VM_DIR: a drive without sparse files needs all of it free"
  elif [[ ! -e $VM_DIR/ready ]]; then
    rm -f "$VM_DIR/data.img"
  fi
}

efi_vars_create() { [[ -f $VM_DIR/efi-vars.fd ]] || mkfile -n 64m "$VM_DIR/efi-vars.fd"; }

# try-omarchy's release: kernel, initramfs and its Arch Linux ARM root file
# system: the DMG checked against its pinned SHA-256, the files inside against
# the release's own manifest. Downloaded once.
live_fetch() {
  local d=$CACHE/live dmg vol app g
  cache_ready || die "could not make $CACHE"
  mkdir -p "$d"
  LIVE_KERNEL=$d/vmlinuz-linux LIVE_INITRD=$d/initramfs-linux.img LIVE_ROOTFS=$d/rootfs.ext4
  # macOS may clear Caches: the marker counts only with the files still there.
  if [[ -f $d/ok-$LIVE_RELEASE && -f $LIVE_KERNEL && -f $LIVE_INITRD && -f $LIVE_ROOTFS ]]; then
    log "live system cached"; return
  fi
  rm -f "$d/ok-$LIVE_RELEASE"
  live_reuse "$d" && return
  dmg=$d/TryOmarchy-$LIVE_RELEASE.dmg
  # Only the app uses this folder: the omacvm command's build-live.sh works in
  # ../build-live and deletes its files when done.
  if [[ ! -f $dmg ]]; then
    log "downloading try-omarchy $LIVE_RELEASE (1.4 GB)"
    download "https://github.com/omacom/try-omarchy/releases/download/$LIVE_RELEASE/TryOmarchy.dmg" \
      "$dmg.part" try-omarchy
    mv "$dmg.part" "$dmg"
  fi
  # The DMG must be the pinned one (src/vm/live/release.sh), then its own
  # manifest vouches for the files inside.
  log "checking the download against its pinned SHA-256"
  [[ $(shasum -a 256 "$dmg" | cut -d' ' -f1) == "$LIVE_DMG_SHA256" ]] ||
    { rm -f "$dmg"; die "TryOmarchy.dmg $LIVE_RELEASE is not the pinned one; deleted it; try again to download it fresh"; }
  vol=$d/mnt; mkdir -p "$vol"
  hdiutil attach -nobrowse -readonly -mountpoint "$vol" "$dmg" >/dev/null || die "could not open $dmg"
  app=$(find "$vol" -maxdepth 2 -name '*.app' | head -1)
  g=$app/Contents/Resources/guest
  local f want got
  for f in vmlinuz-linux initramfs-linux.img rootfs.ext4.zst; do
    want=$(awk -v f="$f" '$2 == f { print $1 }' "$g/SHA256SUMS")
    got=$(shasum -a 256 "$g/$f" | cut -d' ' -f1)
    [[ -n $want && $want == "$got" ]] || { hdiutil detach "$vol" >/dev/null; die "$f: checksum mismatch"; }
  done
  cp "$g/vmlinuz-linux" "$g/initramfs-linux.img" "$d/"
  log "unpacking the live system (6 GB)"
  "$ZSTD" -d -q -f "$g/rootfs.ext4.zst" -o "$d/rootfs.ext4"
  hdiutil detach "$vol" >/dev/null
  touch "$d/ok-$LIVE_RELEASE"
  rm -f "$dmg"
}

# progress_line PHASE NOW DONE TOTAL: a progress line for the app (Creator.swift).
# Only when the app asks (OMACVM_PROGRESS=1): omacvm build runs these scripts
# in a terminal too.
progress_line() {
  [[ ${OMACVM_PROGRESS:-} == 1 ]] || return 0
  printf '{"omacvm_progress": 1, "phase": "%s", "now": "%s", "done": %d, "total": %d}\n' "$1" "$2" "$3" "$4"
}

# bytes_watch NOW TOTAL FILE...: every second a progress line with how many
# bytes of the FILEs are there, until killed or the script ($$) is gone (the
# app's Cancel stops only the script).
bytes_watch() {
  local now=$1 total=$2 f n sz; shift 2
  [[ ${OMACVM_PROGRESS:-} == 1 ]] || return 0
  while kill -0 $$ 2>/dev/null; do
    n=0
    for f in "$@"; do sz=$(stat -f %z "$f" 2>/dev/null || echo 0); n=$((n + sz)); done
    progress_line download "$now" "$n" "$total"
    sleep 1
  done
}

# download URL FILE NOW: curl with a progress line every second for the app
# (size from the server; 0 when it gives none), else curl's own bar.
download() {
  local url=$1 out=$2 total w rc=0
  if [[ ${OMACVM_PROGRESS:-} != 1 ]]; then
    curl -fL --retry 3 --progress-bar -o "$out" "$url"; return
  fi
  total=$(curl -fsIL --max-time 20 "$url" 2>/dev/null | tr -d '\r' |
    awk 'tolower($1) == "content-length:" && $2 ~ /^[0-9]+$/ { n = $2 } END { print n + 0 }') || total=0
  bytes_watch "$3" "${total:-0}" "$out" & w=$!
  curl -fsSL --retry 3 -o "$out" "$url" || rc=$?
  kill "$w" 2>/dev/null || true; wait "$w" 2>/dev/null || true
  [[ $rc == 0 ]] && progress_line download "$3" "$(stat -f %z "$out")" "${total:-0}"
  return "$rc"
}

# others_building: another OmacVM build runs: not this script, what it started
# or what started it (omacvm build, say). It may read a downloads folder.
others_building() {
  local mine=" " p=$$
  while [[ -n $p && $p -gt 1 ]]; do mine+="$p "; p=$(ps -o ppid= -p "$p" | tr -d ' '); done
  # bash running one of the build scripts (not a shell line or an editor that names one)
  local build='^[^ ]*bash ([^-].*/)?((create-vm|prebuilt-vm|build-live|make-image)[.]sh|omacvm build)( |$)'
  # awk reads the lines as bytes: in UTF-8 it stops at one that is not (#545).
  ps -x -ww -U "$(id -u)" -o pid=,ppid=,args= | LC_ALL=C awk -v me=$$ -v mine="$mine" -v build="$build" '
    { pid[NR] = $1; pp[$1] = $2; a = $0; sub(/^ *[0-9]+ +[0-9]+ /, "", a); args[NR] = a }
    END {
      for (i = 1; i <= NR; i++) {
        if (index(mine, " " pid[i] " ") || args[i] !~ build) continue
        q = pid[i]; ours = 0
        for (n = 0; n < 64 && q + 0 > 1; n++) { if (q == me) { ours = 1; break }; q = pp[q] }
        if (!ours) found = 1
      }
      exit !found
    }'
}

# live_reuse DIR: a live system of this release in another downloads folder
# (the Mac's own, or the app's others in OMACVM_LIVE_FROM, one per line) moves
# to DIR instead of being downloaded again: copied (a clone on one APFS drive),
# then deleted there. Any other live system there (an older release, a second
# copy) is of no use then: deleted too. While another build runs, all stay (it
# may read them).
live_reuse() {
  local d=$1 s f busy=0 found=1
  others_building && busy=1
  while IFS= read -r s; do
    [[ -n $s ]] || continue
    s=${s%/}/live
    [[ -d $s && ! -L $s && ! -L ${s%/live} && ! $s -ef $d ]] || continue
    if (( found )) && [[ -f $s/ok-$LIVE_RELEASE && -f $s/vmlinuz-linux && -f $s/initramfs-linux.img && -f $s/rootfs.ext4 ]]; then
      log "moving the live system from $s"
      rm -rf "$d/.moving" && mkdir -p "$d/.moving" || return 1
      for f in vmlinuz-linux initramfs-linux.img rootfs.ext4; do
        cp -c "$s/$f" "$d/.moving/$f" 2>/dev/null || cp "$s/$f" "$d/.moving/$f" ||
          { rm -rf "$d/.moving"; log "could not copy it: downloading instead"; return 1; }
      done
      for f in vmlinuz-linux initramfs-linux.img rootfs.ext4; do
        mv -f "$d/.moving/$f" "$d/$f" || { rm -rf "$d/.moving"; return 1; }
      done
      rmdir "$d/.moving" && touch "$d/ok-$LIVE_RELEASE" || return 1
      found=0
    fi
    (( busy )) && continue
    rm -f "$s"/ok-* && rm -f "$s/vmlinuz-linux" "$s/initramfs-linux.img" "$s/rootfs.ext4" "$s"/TryOmarchy-*.dmg || true
  done <<<"$(printf '%s\n%s\n' "$HOME/Library/Caches/omacvm" "${OMACVM_LIVE_FROM:-}")"
  return $found
}

# home_disk_whole: data.img is as long as HOME_GB says, or there is none. A copy that stopped half
# way is shorter: the VM would only stop at boot, in emergency mode. No path of OmacVM's leaves it
# so: a build and a larger size make the file long first (disks_create, VMDisk.growHome), a move to
# another drive copies beside it and renames the whole folder. -L: it may be a link to another drive.
home_disk_whole() {
  local b
  [[ -n $HOME_GB ]] || return 0
  b=$(stat -L -f %z "$VM_DIR/data.img" 2>/dev/null) || b=0
  (( b >= 10#$HOME_GB * 1024 * 1024 * 1024 ))
}

# qemu_headless NAME ARGS...: QEMU without a window, serial console in
# logs/NAME-console.log, SSH on 127.0.0.1:SSH_PORT.
qemu_headless() {
  local name=$1; shift
  # As the app before its start (VMConfig.filesProblem): the VM would stop at boot without its /home.
  [[ -z $HOME_GB || -f $VM_DIR/data.img ]] ||
    die "$NAME has a home disk, but data.img is missing in $VM_DIR: put the file back, then start again"
  home_disk_whole || die "$NAME's home disk is cut short: data.img in $VM_DIR is shorter than HOME_GB=$HOME_GB in vm.env says: put the whole file back, then start again"
  rm -f "$QMP"
  # Always QEMU's user network here (SSH on 127.0.0.1): say so for app_ip (src/lib/app.sh).
  echo "slirp headless" > "$LOG/network"
  OMACVM_SLIRP_HOST_PORTS=$HOST_PORTS \
  "$QEMU" -name "$(qe "$NAME")" -machine virt,gic-version=3 -accel hvf -cpu host,pmu=off \
    -smp "$CPUS" -m "${MEM_MB}M" -nodefaults -display none -monitor none \
    -action reboot=reset,shutdown=poweroff -boot menu=on,splash-time=0 \
    -serial "file:$(qe "$LOG/$name-console.log")" \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" -device virtio-net-pci,netdev=net0,romfile= \
    -device virtio-rng-pci -qmp "unix:$(qe "$QMP"),server=on,wait=off" "$@" ${HOME_DISK[@]+"${HOME_DISK[@]}"} \
    > "$LOG/$name-qemu.log" 2>&1 &
  echo $! > "$PIDFILE"
  sleep 1
  kill -0 "$(cat "$PIDFILE")" 2>/dev/null || die "QEMU did not start: $(tail -3 "$LOG/$name-qemu.log")"
}

qemu_running() { [[ -f $PIDFILE ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }
qemu_wait_exit() {   # [seconds]
  local i
  for ((i = 0; i < ${1:-120}; i++)); do qemu_running || return 0; sleep 1; done
  return 1
}
qmp() { printf '{"execute":"qmp_capabilities"}\n{"execute":"%s"}\n' "$1" | nc -U -w 2 "$QMP" >/dev/null 2>&1; }
qemu_quit() { qmp quit || true; qemu_wait_exit 10 || kill "$(cat "$PIDFILE")" 2>/dev/null || true; }

# The first line of FILE... that says the VM's disk failed: btrfs or ext4
# errors, or a file system that went read-only (2026-10-09: a VM copied while
# it ran came up with "BTRFS error ... bad tree block start", then "Read-only
# file system", and Update VM waited forever). Exit 1 without one.
disk_error() {
  LC_ALL=C grep -h -m 1 -a -E 'BTRFS (error|critical)|EXT4-fs error|Read-only file system|[Rr]emounting filesystem read-only|forced readonly' \
    "$@" 2>/dev/null | printable | head -1 | grep .
}

vssh() {
  ssh -i "${VM_KEY:-$KEY}" -i "$KEY" -o IdentitiesOnly=yes -p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR root@127.0.0.1 "$@"
}
# wait_ssh [SECONDS] [refused]: until the VM lets us in over SSH (0), or not
# within SECONDS (1). With "refused": 2 at the first "Permission denied": the
# VM is up but turns our keys down, and waiting does not change that (its
# authorized_keys is on disk; each try also counts against us in sshd's
# PerSourcePenalties). Builds keep the plain wait: a prebuilt VM's first boot
# writes root's key while its sshd already runs.
wait_ssh() {
  local i e
  for ((i = 0; i < ${1:-300}; i += 3)); do
    qemu_running || return 1
    e=$(vssh true < /dev/null 2>&1 >/dev/null) && return 0
    [[ ${2:-} == refused && $e == *"Permission denied"* ]] && return 2
    sleep 3
  done
  return 1
}

# ssh_why FILE: why SSH did not get in, in plain words, from ssh's own
# messages in FILE (never a second connection: each one counts against the
# Mac in sshd's PerSourcePenalties).
ssh_why() {
  local e; e=$(tr -d '\r' < "$1" 2>/dev/null | printable | grep -v '^ *$' | tail -1 | cut -c1-160) || e=""
  case $e in
    *"Permission denied"*) echo "it turns this VM folder's SSH key down" ;;
    *"Connection refused"*) echo "nothing takes SSH yet: the VM is starting, or its SSH stopped" ;;
    *[Tt]imed\ out*|*[Tt]imeout*) echo "SSH did not answer in time: the VM is busy, or its network is down" ;;
    ""|*[Rr]eset*|*[Cc]losed*|*kex_exchange*|*"Broken pipe"*)
      echo "SSH closed the connection: the VM is busy or starting, or turns this Mac away for a while after many tries" ;;
    *) echo "ssh says: $e" ;;
  esac
}
# ssh_ready SECONDS: until the VM lets us in over SSH (0), for up to SECONDS
# by the clock (0: one try); 2 at once at "Permission denied" (waiting does
# not change that); 1 when not, with SSH_WHY (ssh_why). A VM that just came
# up can let SSH in once and then not for a moment (its firewall or network
# still starting, sshd turning the Mac away after many tries): v340-m2.
SSH_WHY=""
ssh_ready() {
  local end e
  end=$(( $(date +%s) + ${1:-0} ))
  e=$(mktemp -t omacvm-ssh) || return 1
  while :; do
    if vssh true < /dev/null > /dev/null 2> "$e"; then rm -f "$e"; SSH_WHY=""; return 0; fi
    SSH_WHY=$(ssh_why "$e")
    grep -q 'Permission denied' "$e" && { rm -f "$e"; return 2; }
    (( $(date +%s) < end )) || break
    sleep "${OMACVM_SSH_PAUSE:-5}"
  done
  rm -f "$e"
  return 1
}

# Text from the VM on its way to the app or a terminal: colour codes out, then
# only printable ASCII and tabs (no other escape sequences: a guest could set
# the window title or the Mac's clipboard), lines cut at 240 characters.
# Line by line, so progress still shows as it comes.
printable() {
  LC_ALL=C sed -l -e $'s/\x1b\\[[0-9;]*m//g' -e 's/[^[:print:][:blank:]]//g' -e 's/^\(.\{240\}\).*/\1/'
}

# run_logged LOGFILE CMD...: CMD's output to LOGFILE, its "==>" and progress
# lines to us. Lines starting with "| " are raw output (src/vm/progress.sh):
# only for the log, the app shows its tail.
run_logged() {
  local f=$1 rc; shift
  set +e
  "$@" 2>&1 | tee "$f" | printable | grep --line-buffered -v '^| ' |
    grep --line-buffered -E '^==>|^\{"omacvm_progress": 1, |ERROR|[Ee]rror:|failed'
  rc=${PIPESTATUS[0]}
  set -e
  return "$rc"
}

# driver_warning: a new VM gets Arch Linux ARM's newest kernel, which the
# patches of OmacVM's graphics driver may not fit yet. The app shows this line
# after the setup; omacvm check has it too ("Graphics driver").
driver_warning() {
  local s
  s=$(vssh "omacvm-virtio-gpu-build --status" < /dev/null 2>/dev/null | printable) || true
  case $s in
    *"no build: "*) echo "WARN: The VM works, but without OmacVM's graphics driver (${s%% (this start: *})" ;;
  esac
}

# Which Omarchy a new VM gets: "4.5", Omarchy 4.5 on Omarchy's own aarch64
# repos (guest/omarchy-move.sh; always the latest stable release). Tests
# only: OMACVM_TEST_OMARCHY=4.0 builds omarchy-mac 4.0 as before 3.4.0;
# OMACVM_TEST_OMARCHY_CHANNEL another of 4.5's channels (rc, edge).
omarchy_route() { [[ ${OMACVM_TEST_OMARCHY:-} == 4.0 ]] && echo 4.0 || echo 4.5; }
omarchy45_channel() {
  case ${OMACVM_TEST_OMARCHY_CHANNEL:-stable} in stable|rc|edge) echo "${OMACVM_TEST_OMARCHY_CHANNEL:-stable}" ;; *) echo stable ;; esac
}

# omarchy-mac's release lane: stable once published, else rc.
omarchy_channel() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 \
    https://api.github.com/repos/omarchy-mac/omarchy-pkgs-aarch64/releases/tags/stable) || code=0
  [[ $code == 200 ]] && echo stable || echo rc
}
