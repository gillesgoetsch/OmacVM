#!/bin/bash
# Move an OmacVM.app VM from Omarchy 4.0 (omarchy-mac) to Omarchy 4.5 on the
# official aarch64 repos, with a backup first: "Move to Omarchy 4.5" in the
# VM window (OmarchyMoveCard.swift; rules in OmacVMWindow/OmarchyMove.swift).
#   move-vm.sh VM_DIR plan           the Mac's checks: need=, free=, apfs=, problem= (exit 3: blocked)
#   move-vm.sh VM_DIR run            the move, or its resume (the VM off)
#   move-vm.sh VM_DIR undo           the backup's disk back (the VM off); the moved disk goes
#   move-vm.sh VM_DIR delete-backup  the backup goes (after a move); Undo is no longer possible
#   move-vm.sh VM_DIR keep           a stopped move past its package switch: keep this disk as it is (the backup stays)
#   move-vm.sh VM_DIR settle         the VM a killed move left running (an app crash): shut down
#   move-vm.sh VM_DIR status         the journal and the backup's size
# The journal is VM_DIR/move-4.5 (key=value, format=1); the backup is
# VM_DIR/before-omarchy-4.5/ (APFS clones of disk.img and efi-vars.fd, copies
# of the small records, README.txt). A file VM_DIR/move-4.5.stop asks a run
# to stop at the next safe point (the app's Stop and Quit); the guest never
# stops inside its package switch. Progress lines as update-vm.sh ("STEP
# n/8", "==>"); SSH that turns the folder's key down: "FIX ssh-key" with the
# app's answer on stdin, as update-vm.sh. A move whose script was killed
# (the app crashed, the Mac logged out) leaves its VM running without a
# window: settle, and run, undo and keep before they act, find that QEMU
# (its serial console is the move's log, its disk this VM's), ask the guest
# to stop at a safe point, wait until its move no longer runs (up to 16
# minutes inside the package switch), take its last word into the journal,
# and only then shut it down (SSH, ACPI). The guest's word on whether the
# move can go on wins over the Mac's: when the Mac did not hear its last
# word (the VM stopped inside the switch), the journal says ask_guest=1 and
# Resume boots the VM and asks it before anything else changes. The guest
# side is /usr/local/share/omacvm/guest/omarchy-move.sh (work/v340/contract.md,
# work/v340/fix3/contract-notes.md).
# Exit: 0 done, 1 failed (the journal says why and whether Resume works),
# 2 usage, 3 refused (nothing changed). OMACVM_MOVE_NO_MAC=1 (test rows): the
# Mac's helpers are left as they are (apply-vm.sh --no-mac).
set -euo pipefail
exec 3<&0 < /dev/null
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/vm-common.sh"

[[ $# -eq 2 ]] || { echo "usage: move-vm.sh VM_DIR plan|run|undo|delete-backup|keep|settle|status" >&2; exit 2; }
CMD=$2
case $CMD in plan|run|undo|delete-backup|keep|settle|status) ;; *) echo "move-vm.sh: unknown command $CMD" >&2; exit 2 ;; esac
vm_load "$1"
J=$VM_DIR/move-4.5
B=$VM_DIR/before-omarchy-4.5
STOP=$VM_DIR/move-4.5.stop
G=/usr/local/share/omacvm/guest/omarchy-move.sh
STEPS=8
# The records the backup keeps beside the disk (Undo puts them back).
RECORDS=(vm.env features graphics omacvm-version guest-pointer omarchy)

# ---------- the journal ----------
jget() { [[ -f $J ]] && sed -n "s/^$1=//p" "$J" | head -1 || true; }
jset() {   # jset KEY VALUE [KEY VALUE ...]: one write, never half written
  local tmp=$J.new k v
  [[ -f $J ]] && cp "$J" "$tmp" || echo "format=1" > "$tmp"
  while (( $# >= 2 )); do
    k=$1 v=${2//$'\n'/ }; shift 2
    v=${v:0:400}
    if grep -q "^$k=" "$tmp"; then
      awk -v k="$k" -v v="$v" 'BEGIN { FS = OFS = "=" } $1 == k { print k "=" v; next } { print }' "$tmp" > "$tmp.2" && mv -f "$tmp.2" "$tmp"
    else
      printf '%s=%s\n' "$k" "$v" >> "$tmp"
    fi
  done
  mv -f "$tmp" "$J"
}
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
# The Mac's start time: a pid from before a restart is someone else's now.
boot_time() { sysctl -n kern.boottime | sed -n 's/^{ sec = \([0-9]*\),.*/\1/p'; }
alive() {
  local p b; p=$(jget pid); b=$(jget boot)
  [[ $p =~ ^[0-9]+$ ]] && (( p > 1 && p != $$ )) && kill -0 "$p" 2>/dev/null || return 1
  [[ -z $b || $b == "$(boot_time)" ]]
}

# Other programs' text is read with LC_ALL=C (AGENTS.md section 8: one line
# that is not UTF-8 stops grep and awk in a UTF-8 locale).
# Never "| grep -q" here: under pipefail its early exit fails ps with SIGPIPE,
# and a VM that runs reads as none (STANDARDS 52).
in_use() {   # a QEMU (this app's, another copy's, omacvm start's) has the disk open
  local n
  n=$(ps -x -U "$(id -u)" -o args= | LC_ALL=C grep -v grep | LC_ALL=C grep -cF -- "file=$(qe "$VM_DIR/disk.img"),") || true
  [[ ${n:-0} != 0 ]] && return 0
  # Spotlight and backup readers open a new file for a moment: only a VM counts.
  n=$(/usr/sbin/lsof -F c -- "$VM_DIR/disk.img" 2>/dev/null | LC_ALL=C grep -ciE '^c(OmacVM|qemu)') || true
  [[ ${n:-0} != 0 ]]
}
# Which process has the disk: for logs/move-in-use.log only, never for the
# window (a reason says what to do, not a process line).
note_in_use() {
  { date '+%Y-%m-%d %H:%M:%S'
    ps -x -U "$(id -u)" -o pid=,comm= -o args= | LC_ALL=C grep -v grep | LC_ALL=C grep -F -- "file=$(qe "$VM_DIR/disk.img"),"
    /usr/sbin/lsof -F pc -- "$VM_DIR/disk.img" 2>/dev/null | paste -sd' ' -
  } 2>/dev/null | cut -c1-300 >> "$LOG/move-in-use.log" || true
}
# A VM still going away (killed, its memory not handed back yet) is waited
# for: a few seconds, not a reason to refuse.
wait_unused() {   # [seconds]
  local i
  for ((i = 0; i < ${1:-${OMACVM_MOVE_GONE_SECONDS:-30}}; i++)); do in_use || return 0; sleep 1; done
  in_use && { note_in_use; return 1; }
  return 0
}
RUNS_TEXT="$NAME runs, in a window of OmacVM or another app"

# The QEMU of a move whose script is gone (an app crash): only a process with
# this VM's disk AND the move's serial console is one.
move_qemu() {
  local cons disk
  cons="file:$(qe "$LOG/move-console.log")" disk="file=$(qe "$VM_DIR/disk.img"),"
  ps -x -U "$(id -u)" -o pid= -o args= | LC_ALL=C grep -F -- "-serial $cons" | LC_ALL=C grep -F -- "$disk" |
    LC_ALL=C awk -v me=$$ '$1 != me { print $1; exit }' || true
}
alloc_bytes() { echo $(( $(stat -f %b "$1") * 512 )); }
free_bytes() { echo $(( $(df -k "$VM_DIR" | awk 'NR==2 { print $4 }') * 1024 )); }
clones_ok() {   # the VM folder's volume is APFS: cp -c makes clones there (elsewhere it copies, rc 0)
  local dev t=$VM_DIR/.move-clone-test ok=1
  dev=$(df "$VM_DIR" | awk 'NR == 2 { print $1 }')
  [[ -n $dev ]] && /sbin/mount | awk -v d="$dev" '$1 == d' | grep -q '(apfs[,)]' || return 1
  rm -f "$t" "$t.c"; echo x > "$t"
  cp -c "$t" "$t.c" 2>/dev/null || ok=0
  rm -f "$t" "$t.c"; (( ok ))
}
# What the guest says is data: one JSON object, read with plutil, cut short.
jv() { plutil -extract "$1" raw -o - -- "$2" 2>/dev/null | printable | head -1 | cut -c1-300 || true; }
gb() { awk -v b="$1" 'BEGIN { g = b / 1073741824; if (g >= 10) printf "%d GB", g + 0.5; else printf "%.1f GB", g }'; }

# ---------- the guest over SSH, after a boot or a restart ----------
# A VM that just came up can let SSH in once and then not for a moment (its
# firewall or network still starting, a busy first minute after a cut-off,
# sshd turning the Mac away for a while after many tries): v340-m2 kill-pre
# had three Resumes fail with no cut-off that way, each with a wrong reason.
# So every call after a boot is tried again while ssh itself fails (exit
# 255), the VM runs and its console shows no GRUB prompt, for up to
# OMACVM_MOVE_SSH_SECONDS (120). The command's own exit is its answer, never
# tried again. SSH_WHY (vm-common.sh) keeps ssh's last word for the reason.
SSH_SECONDS=${OMACVM_MOVE_SSH_SECONDS:-120}
vtry() {   # COMMAND: its stdout, stderr and exit; 255 = SSH did not get in
  local end rc out=$LOG/move-ssh.out err=$LOG/move-ssh.err
  end=$(( $(date +%s) + SSH_SECONDS ))
  while :; do
    rc=0; vssh "$1" < /dev/null > "$out" 2> "$err" || rc=$?
    if (( rc != 255 )); then cat "$out"; cat "$err" >&2; rm -f "$out" "$err"; return "$rc"; fi
    SSH_WHY=$(ssh_why "$err")
    grep -q 'Permission denied' "$err" && break
    qemu_running && ! grub_prompt && (( $(date +%s) < end )) || break
    sleep "${OMACVM_SSH_PAUSE:-5}"
  done
  rm -f "$out" "$err"
  return 255
}
# vtry gave up (STEP WHAT): the VM at GRUB's prompt (Undo), stopped (a cut-off),
# or running and silent (Resume tries again; the guest's word, if it was to
# be asked, is still to be asked).
ssh_lost() {
  if grub_prompt; then qemu_quit; jset ask_guest 0; fail "$1" "$NO_BOOT_TEXT" 0 no-boot; fi
  qemu_running || cut_off "$1" "The VM stopped during the move (log: $LOG/move-console.log)." vm-stopped
  fail "$1" "$NAME does not answer over SSH while $2 (${SSH_WHY:-no answer}; tried for $SSH_SECONDS s). Resume tries again; Undo brings the disk from before the move back." "$(res_now)" ssh
}

# The guest's move, as it says itself (status --json into FILE): 0 when it
# answered with a state. After a boot its journal may not be readable at
# once: asked again while the time lasts. "once": one try (settle's loop).
guest_status() {   # FILE [once]
  local end rc
  end=$(( $(date +%s) + SSH_SECONDS ))
  while :; do
    rc=0
    if [[ ${2:-} == once ]]; then vssh "$G status --json" < /dev/null > "$1.new" 2>/dev/null || rc=$?
    else vtry "$G status --json" > "$1.new" 2>/dev/null || rc=$?; fi
    if (( rc == 0 )) && [[ -n $(jv state "$1.new") ]]; then mv -f "$1.new" "$1"; return 0; fi
    rm -f "$1.new"
    (( rc == 255 )) || SSH_WHY="its move's status gave no state (exit $rc)"
    [[ ${2:-} != once ]] && (( rc != 255 )) && qemu_running && ! grub_prompt && (( $(date +%s) < end )) || return 1
    sleep "${OMACVM_SSH_PAUSE:-5}"
  done
}
# The guest's last word into the journal: whether its switch began, whether
# the move can go on. Final: nothing left to ask.
guest_word() {   # FILE
  local c=0 r=0
  [[ $(jv commit_started "$1") == true ]] && c=1
  [[ $(jv resumable "$1") == true ]] && r=1
  jset commit_started "$c" resumable "$r" ask_guest 0 guest_switch "$(jv switch "$1" | tr -cd 'a-z-' | cut -c1-20)"
}
# After a cut-off (the VM stopped or went silent: no last word from the
# guest): the guest's last polled answer. Inside the switch that is "not
# resumable" for now, and Resume asks the VM (ask_guest).
res_now() { [[ $(jget commit_started) == 1 && $(jget resumable) != 1 ]] && echo 0 || echo 1; }
cut_off() {   # STEP REASON CODE: a VM that stopped or went silent during the move
  local r why; r=$(res_now)
  why=$(disk_why) || why=$2
  if (( r == 0 )); then
    jset ask_guest 1
    disk_why > /dev/null || why="$NAME stopped while Omarchy's packages were being switched. Resume asks the VM whether the move can go on; Undo brings the disk from before the move back."
  fi
  fail "$1" "$why" "$r" "$3"
}
# A VM stopped at GRUB's prompt (its boot files lost by a cut-off before they
# were on the disk: v340-l3 kill-early) does not come up by waiting.
grub_prompt() { LC_ALL=C grep -a -q -E '(^|[^[:alnum:]_-])grub( rescue)?> ?' "$LOG/move-console.log" 2>/dev/null; }
# The guest's move may be inside Omarchy's package switch, or after it in
# Omarchy's own update (pacman too), and its last word (the Mac's last
# poll) did not say it was over: from step 5 on. A shutdown then waits for
# the guest's own safe point, up to its unit's stop time (900 s) + a minute.
may_switch() {
  local s; s=$(jget step)
  [[ $s =~ ^[0-9]+$ ]] && (( s >= 5 )) || return 1
  case $(jget guest_state) in done|failed|refused|stopped|interrupted) return 1 ;; esac
  return 0
}
SWITCH_SECONDS=${OMACVM_MOVE_SWITCH_SECONDS:-${OMACVM_MOVE_SETTLE_SECONDS:-960}}
# wait_ssh, but 3 at once for a VM at GRUB's prompt.
wait_up() {   # SECONDS [refused]: by the clock (one try can take seconds of its own)
  local e end=$(( $(date +%s) + $1 ))
  while (( $(date +%s) < end )); do
    qemu_running || return 1
    grub_prompt && return 3
    e=$(vssh true < /dev/null 2>&1 >/dev/null) && return 0
    [[ ${2:-} == refused && $e == *"Permission denied"* ]] && return 2
    sleep "${OMACVM_SSH_PAUSE:-3}"
  done
  grub_prompt && return 3
  return 1
}
NO_BOOT_TEXT="$NAME stops at its boot menu's prompt and does not start. Undo brings the disk from before the move back."

# The Mac's checks (OmarchyMove.problem says the same in the window).
mac_problem() {
  wait_unused || { echo "$RUNS_TEXT: shut it down there first."; return; }
  # Undo puts disk.img back; the home on data.img would keep what 4.5 changed in it.
  [[ -z $HOME_GB ]] || { echo "This VM has a home disk, which the move's backup and Undo do not cover. Build a new VM on Omarchy 4.5 instead."; return; }
  clones_ok || { echo "The backup needs the VM on a Mac-formatted (APFS) drive. Move the VM in Storage & Updates first."; return; }
  [[ -f $VM_DIR/disk-resize ]] && { echo "A change of the disk's size is not finished. Start the VM once (or go back) first."; return; }
  grep -qx grow "$VM_DIR/disk-jobs" 2>/dev/null && { echo "Omarchy grows into the disk's new size at the next start. Start the VM once first."; return; }
  # A backup made already (a resume) holds its blocks: the downloads and the reserve are what is left to find.
  local need free
  if [[ -f $B/disk.img ]]; then need=$(( (10 + 4) << 30 )); else need=$(( $(alloc_bytes "$VM_DIR/disk.img") + ((10 + 4) << 30) )); fi
  free=$(free_bytes)
  (( free >= need )) || { echo "Not enough free space: the move needs $(gb "$need") free on this drive, it has $(gb "$free")."; return; }
  return 0
}

# The guest's own logs beside the app's (logs/move-4.5.log, and Omarchy's own
# update's: the move's last part runs omarchy update), while the VM answers.
copy_guest_logs() {
  local f
  for f in omacvm-move-45:move-4.5 omacvm-system-update:move-system-update; do
    if vssh "cat /var/log/${f%%:*}.log" < /dev/null 2>/dev/null | printable > "$LOG/${f#*:}.log.new"; then
      mv -f "$LOG/${f#*:}.log.new" "$LOG/${f#*:}.log"
    else
      rm -f "$LOG/${f#*:}.log.new"
    fi
  done
}

# One of run, settle, undo and keep at a time per VM.
LOCKD=$RUN_DIR/$VM_ID.move.lock
take_lock() {
  local h
  if ! mkdir "$LOCKD" 2>/dev/null; then
    h=$(cat "$LOCKD/pid" 2>/dev/null) || h=""
    [[ $h =~ ^[0-9]+$ ]] && (( h != $$ )) && kill -0 "$h" 2>/dev/null && return 1
    rm -rf "$LOCKD"; mkdir "$LOCKD" 2>/dev/null || return 1
  fi
  echo $$ > "$LOCKD/pid"
}
drop_lock() { [[ $(cat "$LOCKD/pid" 2>/dev/null) == "$$" ]] && rm -rf "$LOCKD"; return 0; }

# The VM a killed move left running (its script gone: an app crash, a
# logout): the guest is asked to stop at its next safe point (never inside
# the package switch) and asked again until its move no longer runs (16
# minutes inside the switch, else 3); its last word goes into the journal
# (whether the move can go on: the guest's, not the Mac's last poll). Only
# then it is shut down over SSH and by ACPI, and ended if it does not go.
# Without the guest's last word after the switch began, Resume asks it first
# (ask_guest). A live move owns its VM.
settle() {
  alive && return 0
  local q i lim gs="" ph="" heard=0 final=0 inside=0 t0 asked=0 off
  q=$(move_qemu)
  if [[ -z $q ]]; then
    [[ -f $J && -n $(jget qemu_pid) && $(jget qemu_pid) != 0 ]] && jset qemu_pid 0
    return 0
  fi
  log "$NAME still runs without a window from the move: shutting it down"
  printf '%s settle: the move'\''s QEMU %s, its script gone\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$q" >> "$LOG/move-in-use.log"
  [[ -f $J ]] && jset settle_pid $$
  lim=${OMACVM_MOVE_SETTLE_SECONDS:-180}
  t0=$(date +%s)
  while kill -0 "$q" 2>/dev/null; do
    if guest_status "$LOG/move-status.json" once; then
      heard=1
      gs=$(jv state "$LOG/move-status.json"); ph=$(jv phase "$LOG/move-status.json")
      [[ $gs == running ]] || { final=1; break; }
      if [[ $ph == commit || $(jv resumable "$LOG/move-status.json") == false ]] && (( ! inside )); then
        inside=1; lim=$SWITCH_SECONDS
        log "Omarchy's packages are being switched in $NAME: waiting for that to end"
      fi
      (( asked )) || { vssh "$G stop" < /dev/null >/dev/null 2>&1 || true; asked=1; }
    fi
    (( $(date +%s) - t0 < lim )) || break
    sleep "${OMACVM_MOVE_POLL:-8}"
  done
  if [[ -f $J ]]; then
    if (( final )); then
      guest_word "$LOG/move-status.json"
    elif (( inside )) || [[ $(jget commit_started) == 1 && $(jget resumable) != 1 ]]; then
      # Still inside the switch at the end of the wait, or never heard: ask it at Resume.
      jset commit_started 1 resumable 0 ask_guest 1
    elif (( ! heard )) && may_switch; then
      # Silent since the Mac's last poll, its move not over: it may have
      # gone on into the switch; Resume asks it first.
      jset ask_guest 1
    fi
  fi
  (( heard )) && copy_guest_logs
  # A clean shutdown: over SSH (Omarchy may hand the power key to its menu),
  # and by ACPI (QMP), which needs no network.
  vssh "systemctl poweroff" < /dev/null >/dev/null 2>&1 || true
  qmp system_powerdown || true
  # The guest's move unit stops at its next safe point on a shutdown, and
  # inside the switch pacman ends it first: while the move may be there
  # (the guest said so, or it is silent and its move was not over), give it
  # its whole time before QEMU is ended.
  off=${OMACVM_MOVE_SETTLE_SECONDS:-180}
  (( ! final )) && { (( inside )) || may_switch; } && off=$SWITCH_SECONDS
  (( off == ${OMACVM_MOVE_SETTLE_SECONDS:-180} )) || log "waiting up to $off s for $NAME to shut down (Omarchy's packages may be being switched)"
  for ((i = 0; i < off; i++)); do kill -0 "$q" 2>/dev/null || break; sleep 1; done
  if kill -0 "$q" 2>/dev/null; then
    log "$NAME did not shut down within $off s: ending it"
    qmp quit || true
    for ((i = 0; i < 10; i++)); do kill -0 "$q" 2>/dev/null || break; sleep 1; done
    kill -TERM "$q" 2>/dev/null || true
    for ((i = 0; i < 10; i++)); do kill -0 "$q" 2>/dev/null || break; sleep 1; done
    kill -KILL "$q" 2>/dev/null || true
    for ((i = 0; i < 30; i++)); do kill -0 "$q" 2>/dev/null || break; sleep 1; done
  fi
  kill -0 "$q" 2>/dev/null && { [[ -f $J ]] && jset settle_pid 0; die "$NAME's VM from the move does not stop"; }
  rm -f "$STOP"
  if [[ -f $J ]]; then
    jset qemu_pid 0 settle_pid 0
    if [[ $(jget state) == running ]]; then
      if [[ $(jget ask_guest) == 1 && $(jget commit_started) != 1 ]]; then
        jset state interrupted pid 0 reason "OmacVM closed during the move, and its VM did not answer before it shut down. Resume asks the VM how far its move got; Undo brings the disk from before the move back."
      elif [[ $(jget ask_guest) == 1 ]]; then
        jset state interrupted pid 0 reason "OmacVM closed while Omarchy's packages were being switched. Resume asks the VM whether the move can go on; Undo brings the disk from before the move back."
      elif [[ $(jget commit_started) == 1 && $(jget resumable) == 0 ]]; then
        jset state interrupted pid 0 reason "The move stopped while Omarchy's packages were being switched, so it cannot go on. Undo brings the disk from before the move back."
      else
        jset state interrupted pid 0 reason "OmacVM closed during the move. Its VM, still running without a window, was shut down at a safe point."
      fi
    fi
  fi
  log "$NAME is shut down"
}

# ---------- plan, status, keep, delete-backup, undo, settle ----------
case $CMD in
plan)
  a=$(alloc_bytes "$VM_DIR/disk.img"); f=$(free_bytes)
  c=1; clones_ok || c=0
  p=$(mac_problem)
  printf 'need=%s\nfree=%s\napfs=%s\nproblem=%s\n' $(( a + ((10 + 4) << 30) )) "$f" "$c" "$p"
  [[ -z $p ]] || exit 3
  exit 0 ;;
status)
  [[ -f $J ]] && cat "$J" || echo "state=none"
  if [[ -d $B ]]; then echo "backup=$B"; fi
  exit 0 ;;
settle)
  take_lock || { echo "the move or its stop runs already"; exit 0; }
  trap drop_lock EXIT
  settle
  exit 0 ;;
keep)
  [[ -f $J ]] || { echo "no move to keep" >&2; exit 3; }
  case $(jget state) in running|failed|interrupted) ;; *) echo "the move is not stopped" >&2; exit 3 ;; esac
  alive && { echo "the move still runs" >&2; exit 3; }
  take_lock || { echo "the move or its stop runs" >&2; exit 3; }
  trap drop_lock EXIT
  settle
  # Only once the guest said its package switch is done (its last word:
  # guest_switch): Omarchy 4.5's packages are in, the steps after it did not
  # all run. Before (not begun, cut off, half) the VM is between 4.0 and 4.5:
  # a kept disk there would get a partial update from OmacVM (the VM refuses
  # it: omarchy-move.sh pending): Resume finishes the move, or Undo.
  [[ $(jget guest_switch) == done ]] || { echo "Omarchy's package switch is not done in the VM: resume or undo the move" >&2; exit 3; }
  jset state kept finished "$(now_iso)"
  echo "KEPT $NAME"; exit 0 ;;
delete-backup)
  [[ -d $B ]] || { jset state done-final; echo "no backup"; exit 0; }
  case $(jget state) in done|kept|undone|done-final|"") ;; *) die "Undo the move or keep this disk first, then delete the backup" ;; esac
  alive && die "the move still runs"
  rm -rf "$B"
  [[ ! -e $B ]] || die "could not delete $B"
  jset state done-final
  echo "DELETED $B"; exit 0 ;;
undo)
  alive && die "$NAME is being moved: stop it first"
  take_lock || die "$NAME is being moved or stopped: wait for it, then undo the move"
  trap drop_lock EXIT
  settle
  wait_unused || die "$RUNS_TEXT: shut it down there, then undo the move."
  if [[ -n $(jget backup_at) && -d $B ]]; then
    # A finished backup (backup_at is written after its last file). Safe to
    # cut off and run again: the records and EFI vars first, the disk last
    # (rename() replaces the moved one at once: the commit point), then the
    # journal, then the folder. A second Undo after a cut finds the records
    # in the backup still and the disk either there or back already. The
    # journal says undoing first: from here only Undo goes on (a Resume
    # would keep a backup whose EFI vars or disk went back already).
    jset state undoing reason "OmacVM quit or the Mac turned off during Undo. Undo again puts the disk from before the move back." resumable 0
    for r in "${RECORDS[@]}"; do
      [[ $r == vm.env ]] && continue
      if [[ -f $B/$r ]]; then cp -p "$B/$r" "$VM_DIR/$r"; else rm -f "$VM_DIR/$r"; fi
    done
    # Only the disk's size of vm.env (CPUs or memory changed since stay).
    gbk=$(sed -n 's/^DISK_GB=//p' "$B/vm.env" 2>/dev/null | head -1)
    if [[ $gbk =~ ^[0-9]+$ ]]; then
      sed -i '' "s/^DISK_GB=.*/DISK_GB=$gbk/" "$VM_DIR/vm.env"
    fi
    [[ -f $B/efi-vars.fd ]] && mv -f "$B/efi-vars.fd" "$VM_DIR/efi-vars.fd"
    [[ ${OMACVM_TEST_UNDO_STOP:-} == disk ]] && exit 1   # src/tests/app-move-vm.sh: cut off before the disk
    [[ -f $B/disk.img ]] && mv -f "$B/disk.img" "$VM_DIR/disk.img"
    sync
    jset state undone finished "$(now_iso)" reason ""
    rm -rf "$B"
    log "the disk from before the move is back"
  elif [[ -d $B ]]; then
    rm -rf "$B"   # a backup cut short (step 3): the VM's disk and records were never changed
  fi
  rm -f "$STOP"
  jset state undone finished "$(now_iso)" reason ""
  echo "UNDONE $NAME"; exit 0 ;;
esac

# ---------- run ----------
[[ -f $VM_DIR/disk.img && -f $VM_DIR/efi-vars.fd && -e $VM_DIR/ready ]] || die "$NAME is not a finished VM"
alive && die "$NAME is being moved already"
take_lock || die "$NAME is being moved already"
trap drop_lock EXIT
# A Resume after an app crash: the VM that move left running goes first (and
# the journal learns how far its guest got).
settle
state=$(jget state)
# Kept (or kept, then the backup deleted) while not on 4.5: a new move (the
# guest's preflight decides). With its backup still there: Undo or Delete first.
on45() { [[ $(cat "$VM_DIR/omarchy" 2>/dev/null) =~ ^4\.([5-9]|[1-9][0-9])|^([5-9]|[1-9][0-9])\. ]]; }
if [[ ($state == kept || $state == done-final) && ! -d $B ]] && ! on45; then
  state=undone
fi
case $state in
  done|kept|done-final) drop_lock; echo "move-vm.sh: $NAME was moved already" >&2; exit 3 ;;
  undoing) drop_lock; echo "move-vm.sh: an Undo of $NAME's move did not finish: Undo again first" >&2; exit 3 ;;
esac
# Undo only when the guest said so (its last word). Without that word after
# its switch began (the Mac's last poll said "inside", or the run died with
# the journal at running), the VM is asked at step 4, before anything else.
if [[ $state == running || $state == failed || $state == interrupted ]] && [[ $(jget commit_started) == 1 && $(jget resumable) == 0 ]]; then
  if [[ $(jget ask_guest) == 1 || $state == running ]]; then
    jset ask_guest 1
  else
    drop_lock
    die "The move stopped while Omarchy's packages were being switched, so it cannot go on. Undo brings the disk from before the move back."
  fi
fi
if [[ -z $state || $state == undone ]]; then
  rm -f "$J"
  jset state running step 0 started "$(now_iso)" finished "" failed_step 0 reason "" code "" resumable 1 commit_started 0 \
    from_omacvm "$(cat "$VM_DIR/omacvm-version" 2>/dev/null || true)" \
    from_disk_gb "$(sed -n 's/^DISK_GB=//p' "$VM_DIR/vm.env" | head -1)" backup_at ""
fi
# How far the last run got: from step 5 on the guest's move may have begun.
PREV_STEP=$(jget step); [[ $PREV_STEP =~ ^[0-9]+$ ]] || PREV_STEP=0
jset state running pid $$ boot "$(boot_time)" reason "" code "" failed_step 0
rm -f "$STOP"

AGENT=$RUN_DIR/$VM_ID.qga
WATCH=""
OUTCOME=""   # done | failed | stopped
STARTED=0    # only a QEMU this run started is ever stopped
stop_vm() {
  (( STARTED )) && qemu_running || return 0
  # The guest's move unit stops at its next safe point on a shutdown (up to
  # 15 minutes inside the package switch): never cut that off early, also
  # when SSH did not take the shutdown (ACPI) and the move may be there.
  if vssh "systemctl poweroff" < /dev/null 2>/dev/null; then qemu_wait_exit "$SWITCH_SECONDS" || qemu_quit
  else
    qmp system_powerdown || true
    if may_switch; then qemu_wait_exit "$SWITCH_SECONDS" || qemu_quit; else qemu_wait_exit 120 || qemu_quit; fi
  fi
}
finish() {
  local rc=$?
  set +e
  [[ -z $WATCH ]] || kill "$WATCH" 2>/dev/null || true
  guest_log
  stop_vm
  rm -f "$AGENT" "$STOP"
  qemu_running || jset qemu_pid 0
  drop_lock
  if [[ $(jget state) == running ]]; then
    # Ended without a word (an error in this script, a signal): stopped, not failed.
    jset state interrupted pid 0 reason "${OUTCOME:-The move stopped (exit $rc).}"
  else
    jset pid 0
  fi
}
trap finish EXIT
trap 'touch "$STOP"' TERM INT HUP
# The app gone (crashed, killed): a write to its pipe fails instead of killing
# this script without its EXIT trap, so the VM still stops at a safe point and
# the journal says where (the window offers Resume or Undo at the next open).
trap '' PIPE
PARENT=$PPID   # the app; gone (crashed, killed): stop at the next safe point

step() { jset step "$1"; echo "STEP $1/$STEPS $2"; }
# The guest's own logs beside the app's, while this run's VM runs.
guest_log() {
  (( STARTED )) && qemu_running || return 0
  copy_guest_logs
}
fail() {   # fail STEP REASON [resumable 0|1] [code]
  jset state failed failed_step "$1" reason "$2" resumable "${3:-1}" code "${4:-}" finished ""
  OUTCOME=failed
  die "$2"
}
stopped() {   # a stop asked for (Stop and Quit): Resume or Undo at the next open
  jset state interrupted reason "Stopped at step $(jget step) of $STEPS (OmacVM quit)."
  OUTCOME=stopped
  echo "STOPPED $NAME"
  exit 1
}
stop_asked() { [[ -e $STOP ]]; }

step 1 "Check this Mac"
p=$(mac_problem) || true
[[ -z $p ]] || fail 1 "$p" 1 mac
stop_asked && stopped

step 2 "Shut down the VM"
wait_unused || fail 2 "$RUNS_TEXT: shut it down there, then move it." 1 runs
log "$NAME is shut down"

step 3 "Back up the disk"
if [[ -n $(jget backup_at) && -f $B/disk.img ]]; then
  log "the backup from $(jget backup_at) is kept"
else
  # Checked again right before: on another file system cp -c copies the whole disk.
  clones_ok || fail 3 "The backup needs the VM on a Mac-formatted (APFS) drive. Move the VM in Storage & Updates first." 1 mac
  rm -rf "$B"; mkdir -p "$B"
  # clonefile: no copy of the data, the two share every block until one changes.
  cp -c "$VM_DIR/disk.img" "$B/disk.img" || { rm -rf "$B"; fail 3 "Could not back up disk.img (APFS clone failed)." 1 backup; }
  cp -c "$VM_DIR/efi-vars.fd" "$B/efi-vars.fd" || { rm -rf "$B"; fail 3 "Could not back up efi-vars.fd." 1 backup; }
  for r in "${RECORDS[@]}"; do [[ ! -f $VM_DIR/$r ]] || cp -p "$VM_DIR/$r" "$B/$r"; done
  cat > "$B/README.txt" <<EOF
$NAME as it was before the move to Omarchy 4.5 ($(date '+%Y-%m-%d %H:%M')).
OmacVM keeps it until you click "Delete the old backup" in the VM's window.
"Undo move" puts this disk back. Do not start a VM from this folder.
EOF
  sync
  jset backup_at "$(now_iso)"
  log "disk.img and its records are backed up in $(basename "$B")"
fi
[[ ${OMACVM_TEST_MOVE_STOP:-} == backup ]] && stopped   # src/tests/app-move-vm.sh: no VM there
stop_asked && stopped

# ---------- the VM, without a window ----------
REASON=$LOG/move-stopped
rm -f "$REASON"
watch_disk() {
  local line
  # Ends with this script ($$ is the script's pid in this subshell too).
  while qemu_running && kill -0 $$ 2>/dev/null; do
    if line=$(disk_error "$LOG/move-console.log"); then printf 'disk %s\n' "$line" > "$REASON"; qemu_quit; return; fi
    sleep 3
  done
}
vm_up() {
  rm -f "$AGENT"
  qemu_headless move "${QEMU_UEFI[@]}" -drive "$DISK_OPT" -device nvme,serial=omacvm,drive=disk,bootindex=0 \
    -device virtio-serial-pci,id=vser0 -chardev "socket,id=qga0,path=$(qe "$AGENT"),server=on,wait=off" \
    -device virtserialport,bus=vser0.0,nr=1,chardev=qga0,name=org.qemu.guest_agent.0
  STARTED=1
  # The journal names this QEMU: after a crash of this script the window finds it (settle).
  jset qemu_pid "$(cat "$PIDFILE")"
  watch_disk &
  WATCH=$!
}
disk_why() {
  local r; r=$(cat "$REASON" 2>/dev/null) || r=""
  [[ $r == disk* ]] && echo "$NAME's disk has errors (the VM says: ${r#disk }). Undo brings the disk from before the move back." && return 0
  return 1
}

step 4 "Update OmacVM in the VM"
vm_up
rc=0; wait_up "${OMACVM_MOVE_BOOT_SECONDS:-300}" refused || rc=$?
if (( rc == 3 )); then
  qemu_quit   # GRUB's prompt: no system to shut down
  jset ask_guest 0
  fail 4 "$NO_BOOT_TEXT" 0 no-boot
elif (( rc == 2 )); then
  log "$NAME doesn't know this VM folder's SSH key: adding it"
  echo "FIX ssh-key"
  fix=""; read -r -t "${OMACVM_FIX_SECONDS:-180}" -u 3 fix || fix=""
  rc=2
  if [[ $fix == added || $fix == present ]]; then rc=0; wait_ssh 60 refused || rc=$?; fi
  (( rc == 0 )) || { echo "SSHKEY refused"; fail 4 "$NAME doesn't let this Mac in over SSH. Click Update VM, then move it again." "$(res_now)" ssh; }
elif (( rc != 0 )); then
  w=$(disk_why) || w="$NAME did not come up within 5 minutes (log: $LOG/move-console.log)."
  fail 4 "$w" "$(res_now)" boot
fi
# A Resume after the guest's move may have begun: the guest says first
# whether it can go on (its journal is on its disk; the Mac's last poll may
# be from before a cut-off), before OmacVM's update changes anything in it.
if (( PREV_STEP >= 5 )); then
  ST=$LOG/move-status.json
  if ! guest_status "$ST"; then
    if grub_prompt || ! qemu_running; then ssh_lost 4 "asking how far its move got"; fi
    fail 4 "$NAME did not say over SSH how far its move got (${SSH_WHY:-no answer}; asked for $SSH_SECONDS s). Resume asks it again; Undo brings the disk from before the move back." "$(res_now)" ask
  fi
  if [[ $(jv resumable "$ST") == false ]]; then
    guest_word "$ST"
    fail 4 "The move stopped while Omarchy's packages were being switched, so it cannot go on. Undo brings the disk from before the move back." 0 undo-only
  fi
  guest_word "$ST"
  log "$NAME says its move can go on ($(jv state "$ST"), after: $(jv phase "$ST" | grep . || echo none))"
fi
exec 3<&-
# apply-vm.sh's first SSH waits as long as vtry (a VM just started or restarted).
export OMACVM_KERNEL_NEW=keep OMACVM_MOVE_RUN=1 OMACVM_APPLY_SSH_SECONDS=$SSH_SECONDS
# Test rows: the Mac's helpers left as they are (as create-vm.sh's OMACVM_CREATE_NO_MAC).
APPLY_ARGS=(); [[ ${OMACVM_MOVE_NO_MAC:-} == 1 ]] && APPLY_ARGS=(--no-mac)
# Why apply stopped, in its own words (its last ERROR line, or apply.sh's own
# "error:" line, which names the part of the copy that failed: #771), for the reason.
apply_why() { printable 2>/dev/null < "$LOG/move-apply.log" | LC_ALL=C sed -n -E 's/^(ERROR|error): //p' | tail -1 | cut -c1-240 | sed 's/\.$//'; }
# Each apply's log is kept (#771): the one before goes to move-apply.log.1, older
# ones move up to .9 (a move cut and resumed often runs 9 or 10 applies), so a
# Resume no longer writes over the apply that failed.
keep_apply_log() {
  local f=$LOG/move-apply.log n
  [[ -s $f ]] || return 0
  for n in 8 7 6 5 4 3 2 1; do [[ -f $f.$n ]] && mv -f "$f.$n" "$f.$((n + 1))"; done
  mv -f "$f" "$f.1"
}
apply_failed() {   # STEP CODE TAIL EXIT: a VM that stopped is a cut-off; else apply's own reason
  printf 'move-vm.sh: apply-vm.sh exit %s\n' "${4:-?}" >> "$LOG/move-apply.log"
  qemu_running || cut_off "$1" "The VM stopped during the move (log: $LOG/move-console.log)." vm-stopped
  local w; w=$(apply_why)
  fail "$1" "$(disk_why || echo "OmacVM did not update in the VM${w:+: $w} (log: $LOG/move-apply.log). $3")" 1 "$2"
}
keep_apply_log
run_logged "$LOG/move-apply.log" "$HERE/apply-vm.sh" "$VM_DIR" ${APPLY_ARGS[@]+"${APPLY_ARGS[@]}"} ||
  apply_failed 4 apply "Nothing of Omarchy was changed." $?
rc=0; vtry "test -x $G" > /dev/null 2>&1 || rc=$?
(( rc != 255 )) || ssh_lost 4 "checking OmacVM's move in it"
(( rc == 0 )) || fail 4 "This VM's OmacVM has no Omarchy move (log: $LOG/move-apply.log)." 1 guest-old
stop_asked && stopped

# The phases' names (contract.md "phases") in plain words.
phase_text() {
  case $1 in
    preflight) echo "Checking the VM" ;; protect) echo "Keeping OmacVM's packages" ;; initramfs) echo "Boot image settings" ;;
    keyring) echo "New package keys" ;; repos) echo "Omarchy 4.5's package sources" ;; download) echo "Downloading packages" ;;
    commit) echo "Switching the packages" ;; platform) echo "Checking the platform" ;; mpv) echo "Video player settings" ;;
    vulkan) echo "The Vulkan driver" ;; kernel) echo "The kernel" ;; update) echo "Omarchy's own update" ;; report) echo "The report" ;;
    *) echo "$1" ;;
  esac
}
# Exit 4 from the guest: go on later. pacman-busy (contract v5: another
# pacman in the VM, e.g. Omarchy's update check) is not the network.
later_text() {
  case $1 in
    pacman-busy) echo "Resume goes on once it is done." ;;
    *) echo "Check the Mac's network, then Resume." ;;
  esac
}
step 5 "Switch Omarchy's packages"
PF=$LOG/move-preflight.json ST=$LOG/move-status.json
moved_already=0
# A resume after the guest finished (a later step failed): its own journal says done.
if [[ $(jget commit_started) == 1 ]]; then
  guest_status "$ST" || ssh_lost 5 "asking how far its move got"
  if [[ $(jv state "$ST") == done ]]; then
    moved_already=1
    jset guest_switch done
    log "the move in $NAME is done already"
  fi
fi
if [[ $(jget commit_started) != 1 ]]; then
  prc=0; vtry "$G preflight --json" > "$PF" 2>> "$LOG/move-apply.log" || prc=$?
  (( prc != 255 )) || ssh_lost 5 "checking it before the move"
  code=$(jv code "$PF"); why=$(jv reason "$PF")
  if [[ $code == already-moved ]]; then
    moved_already=1
    log "Omarchy in $NAME is 4.5 already"
  elif (( prc == 4 )) || [[ $prc == 3 && $code == pacman-busy ]]; then
    # pacman-busy: exit 4 on a Resume, 3 on a first run (contract v5); either
    # way another pacman passes (Omarchy's update check): Resume, never Undo only.
    [[ -n $why ]] || why="Omarchy's package servers did not answer."
    fail 5 "$why $(later_text "$code")" 1 "${code:-repos-unreachable}"
  elif (( prc == 3 )); then
    [[ -n $why ]] || why="The VM cannot be moved ($code)."
    fail 5 "$why Undo brings the disk from before back." 0 "$code"
  elif (( prc != 0 )); then
    fail 5 "The VM's check before the move failed (exit $prc, log: $LOG/move-preflight.json)." 1 preflight
  else
    log "$(jv omarchy "$PF") ($(jv lane "$PF") $(jv channel "$PF")) to $(jv target.omarchy "$PF") (stable)"
  fi
fi
if (( ! moved_already )); then
  # start checks again (resume-aware) and answers like preflight when it will not.
  # A start that was in fact taken before SSH failed says "running" the second time.
  # The guest's last word from an earlier run (stopped, failed) is not this
  # run's: its move may go on into the switch at once, and a settle after a
  # crash before the first poll must wait for it (may_switch).
  jset guest_state "" guest_phase ""
  src=0; vtry "$G start" > "$ST" 2>> "$LOG/move-apply.log" || src=$?
  (( src != 255 )) || ssh_lost 5 "starting its move"
  if (( src == 3 )) && [[ $(jv code "$ST") == already-moved ]]; then
    moved_already=1
    log "Omarchy in $NAME is 4.5 already"
  elif (( src == 3 )) && [[ $(jv code "$ST") != pacman-busy ]]; then
    fail 5 "$(jv reason "$ST" | grep . || echo "The VM refused the move.") Undo brings the disk from before back." 0 "$(jv code "$ST")"
  elif (( src == 4 || src == 3 )); then   # 3: pacman-busy on a first run
    fail 5 "$(jv reason "$ST" | grep . || echo "Omarchy's package servers did not answer.") $(later_text "$(jv code "$ST")")" 1 "$(jv code "$ST")"
  elif (( src != 0 )); then
    fail 5 "The move did not start in the VM (exit $src)." 1 start
  fi
  last="" since=$(date +%s) lost=0 asked_stop=0
  while (( ! moved_already )); do
    sleep "${OMACVM_MOVE_POLL:-8}"
    kill -0 "$PARENT" 2>/dev/null || touch "$STOP"
    if ! qemu_running; then
      cut_off 5 "The VM stopped during the move (log: $LOG/move-console.log)." vm-stopped
    fi
    if ! vssh "$G status --json" < /dev/null > "$ST.new" 2>/dev/null; then
      lost=$((lost + 1))
      (( lost < 40 )) || cut_off 5 "The VM stopped answering during the move." no-answer
      continue
    fi
    lost=0; mv -f "$ST.new" "$ST"
    gs=$(jv state "$ST"); ph=$(jv phase "$ST"); pi=$(jv phase_index "$ST")
    [[ $(jv commit_started "$ST") == true ]] && jset commit_started 1
    # The guest's last word, for a settle after a crash (may_switch).
    r=1; [[ $(jv resumable "$ST") == false ]] && r=0
    jset resumable "$r" guest_state "$gs" guest_phase "$ph" guest_switch "$(jv switch "$ST" | tr -cd 'a-z-' | cut -c1-20)"
    if [[ $ph != "$last" && -n $ph ]]; then
      log "$(phase_text "$ph") (part ${pi:-?} of 13)"
      last=$ph since=$(date +%s)
    fi
    case $gs in
      done) break ;;
      failed|refused)
        res=1; [[ $(jv resumable "$ST") == false ]] && res=0
        jset ask_guest 0
        fail 5 "$(jv reason "$ST" | grep . || echo "The move failed in the VM.") (log: $LOG/move-4.5.log)" "$res" "$(jv code "$ST")" ;;
      stopped)
        stopped ;;
      interrupted)   # the guest's unit ended without a word (killed): as its journal says
        res=1; [[ $(jv resumable "$ST") == false ]] && res=0
        jset ask_guest 0
        fail 5 "The move stopped in the VM without finishing (log: $LOG/move-4.5.log)." "$res" interrupted ;;
      running|none) ;;   # none: the unit has not written its first state yet
      *) fail 5 "The VM says the move is '$gs'." 1 state ;;
    esac
    if stop_asked && (( ! asked_stop )); then
      # Stops at the next phase boundary, never inside the package switch.
      # Not taken (SSH): asked again at the next poll.
      if vssh "$G stop" < /dev/null >/dev/null 2>&1; then
        asked_stop=1
        log "stopping after this part"
      fi
    fi
    # Per part: downloads and the switch may take long, the rest not.
    lim=1800; [[ $ph == download || $ph == commit || $ph == update ]] && lim=5400
    if (( $(date +%s) - since > ${OMACVM_MOVE_PART_SECONDS:-$lim} )) && (( ! asked_stop )); then
      vssh "$G stop" < /dev/null >/dev/null 2>&1 || true
      asked_stop=1
      jset reason "Part '$ph' took too long."
      touch "$STOP"
    fi
  done
fi
# The guest's result for the window's details.
vssh "$G status --json" < /dev/null > "$ST" 2>/dev/null || true
jset commit_started 1
stop_asked && stopped

# A restart, so OmacVM's next apply and the check meet the new system's kernel
# (the move replaced the running kernel's modules).
vm_restart() {   # STEP
  local rc=0 b0 b t0 asked=0 end
  # The new boot is told by its boot id: the old system can still answer for
  # a moment after the restart was asked, and a flaky SSH is no sign of it.
  vtry "cat /proc/sys/kernel/random/boot_id" > "$LOG/move-boot-id" 2>/dev/null || rc=$?
  (( rc != 255 )) || ssh_lost "$1" "restarting it"
  b0=$(tr -dc '0-9a-f-' < "$LOG/move-boot-id" | cut -c1-40); rm -f "$LOG/move-boot-id"
  vssh "systemctl reboot" < /dev/null >/dev/null 2>&1 || true
  t0=$(date +%s) end=$(( $(date +%s) + ${OMACVM_MOVE_BOOT_SECONDS:-300} ))
  while :; do
    sleep "${OMACVM_SSH_PAUSE:-2}"
    rc=0; wait_up $(( end - $(date +%s) )) || rc=$?
    (( rc != 3 )) || { qemu_quit; fail "$1" "$NO_BOOT_TEXT" 0 no-boot; }
    (( rc == 0 )) || fail "$1" "$(disk_why || echo "$NAME did not come back after the restart (log: $LOG/move-console.log). Undo brings the disk from before back.")" 1 restart
    [[ -n $b0 ]] || return 0   # no boot id read (not Linux's /proc?): as before, up again is enough
    b=$(vssh "cat /proc/sys/kernel/random/boot_id" < /dev/null 2>/dev/null | tr -dc '0-9a-f-' | cut -c1-40) || b=""
    [[ -n $b && $b != "$b0" ]] && return 0
    # Still the old boot after a minute: the restart was not taken (SSH dropped it): asked once more.
    if (( ! asked && $(date +%s) - t0 > 60 )) && [[ $b == "$b0" ]]; then
      vssh "systemctl reboot" < /dev/null >/dev/null 2>&1 || true; asked=1
    fi
    (( $(date +%s) < end )) || fail "$1" "$NAME did not restart (log: $LOG/move-console.log). Resume tries again." 1 restart
  done
}

step 6 "Update OmacVM again"
vm_restart 6
keep_apply_log
run_logged "$LOG/move-apply.log" "$HERE/apply-vm.sh" "$VM_DIR" ${APPLY_ARGS[@]+"${APPLY_ARGS[@]}"} ||
  apply_failed 6 apply-after "Resume tries again." $?

step 7 "Restart and check"
vm_restart 7
guest_status "$ST" || ssh_lost 7 "asking for its move's state after the restart"
gst=$(jv state "$ST")
[[ $gst == done ]] || fail 7 "After the restart the VM says the move is '${gst:-unknown}'." 1 check
rc=0; vtry "$G record" > "$LOG/move-record.txt" 2>/dev/null || rc=$?
(( rc != 255 )) || ssh_lost 7 "asking which Omarchy it has"
rec=$(printable < "$LOG/move-record.txt" | head -1 | cut -c1-80) || rec=""
rm -f "$LOG/move-record.txt"
[[ $rec =~ ^4\.([5-9]|[1-9][0-9])[.0-9a-z]*\ [a-z0-9-]+ ]] || fail 7 "After the restart the VM says Omarchy is '${rec:-unknown}', not 4.5." 1 check
echo "$rec" > "$VM_DIR/omarchy"
failed_units=$(vtry "systemctl --failed --no-legend --plain | wc -l" 2>/dev/null | tr -dc 0-9) || failed_units=""
[[ -z $failed_units || $failed_units == 0 ]] || log "note: $failed_units system unit(s) failed after the restart (systemctl --failed in the VM)"
log "Omarchy $rec"

step 8 "Shut down"
guest_log
stop_vm
jset state done step 8 finished "$(now_iso)" resumable 1 ask_guest 0
OUTCOME=done
echo "MOVED $NAME"
