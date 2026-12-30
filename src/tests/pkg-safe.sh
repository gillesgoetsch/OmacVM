#!/bin/bash
# Offline test (no VM) of how OmacVM installs packages in a VM: only ones the
# VM lacks, never an update of one it has (src/guest/pkg-add), and that an
# install which breaks the desktop's graphics (GBM) is undone
# (src/guest/gbm-guard). The case of 2026-10-06: a `pacman -Sy` had fetched a
# newer package list, then `pacman -S --needed ... mesa` put Mesa 26.2.4
# (built for LLVM 23) beside LLVM 22: black screen. pacman is a stand-in here
# with an installed list, a package list and a cache.
set -u
cd "$(dirname "$0")/../.." || exit 1
fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/cache"
# Stand-in pacman. $T/db: installed "name version"; $T/sync: the package list
# "name version dep..."; every call that changes something goes to $T/calls.
cat > "$T/bin/pacman" <<'EOF'
#!/bin/bash
db=$T/db; sync=$T/sync
ver() { awk -v n="$1" '$1 == n { print $2 }' "$2"; }
# Like gettext: German output unless the locale is C (LC_ALL, then LANG).
loc() { if [[ ${LC_ALL:-${LANG:-C}} == C* ]]; then cat; else sed 's/installed/installiert/; s/^Depends On     /Hängt ab von   /'; fi; }
case $1 in
  -T) shift; rc=0; for p in "$@"; do [[ -n $(ver "$p" "$db") ]] || { echo "$p"; rc=127; }; done; exit $rc ;;
  -Qq) shift; rc=0; for p in "$@"; do [[ -n $(ver "$p" "$db") ]] && echo "$p" || rc=1; done; exit $rc ;;
  -Qi) echo "Install Reason  : Explicitly installed" ;;
  -Rns) shift; echo "pacman -Rns $*" >> "$T/calls"
      for p in "$@"; do [[ $p == -* ]] || { grep -v "^$p " "$db" > "$db.n"; mv "$db.n" "$db"; }; done ;;
  -Q) [[ $# == 1 ]] && { cat "$db"; exit 0; }
      v=$(ver "$2" "$db"); [[ -n $v ]] && { echo "$2 $v"; exit 0; }; exit 1 ;;
  -S) shift
      if [[ $1 == --print ]]; then
        shift 3   # --print --print-format FMT
        for p in "$@"; do
          [[ $p == --noconfirm ]] && continue
          line=$(awk -v n="$p" '$1 == n' "$sync"); [[ -n $line ]] || { echo "error: target not found: $p" >&2; exit 1; }
          set -- $line; echo "$1 $2"; shift 2
          for d in "$@"; do [[ $d == ~* ]] && continue; s=$(ver "$d" "$sync"); [[ -n $s ]] || continue; i=$(ver "$d" "$db"); [[ -z $i || $(vercmp "$s" "$i") == 1 ]] || continue
            if [[ -n $i ]] && grep -qxs "$d" "$T/held"; then   # pacman 7.1's words, the second line on stdout
              echo "error: failed to prepare transaction (could not satisfy dependencies)" >&2
              echo ":: unable to satisfy dependency '$d>=$s' required by $p"; exit 1
            fi
            echo "$d $s"; done
        done
        exit 0
      fi
      echo "pacman -S $*" >> "$T/calls"
      if [[ -e $T/mirrors-gone ]]; then
        for p in "$@"; do [[ $p == -* ]] || echo "error: failed retrieving file '$p-1-aarch64.pkg.tar.xz' from mirror.archlinuxarm.org : The requested URL returned error: 404" >&2; done
        echo "error: failed to commit transaction (failed to retrieve some files)" >&2; exit 1
      fi
      for p in "$@"; do [[ $p == -* ]] && continue; s=$(ver "$p" "$sync")
        grep -v "^$p " "$db" > "$db.n"; echo "$p $s" >> "$db.n"; mv "$db.n" "$db"; done ;;
  -Sl) while read -r n v _; do i=$(ver "$n" "$db"); echo "extra $n $v${i:+ [installed${i/#/: }]}" |
         sed 's/ \[installed: '"$v"'\]$/ [installed]/' | loc; done < "$sync" ;;
  -Qu) rc=1; while read -r n v _; do i=$(ver "$n" "$db"); [[ -n $i ]] || continue
         [[ $(vercmp "$v" "$i") == 1 ]] || continue
         h=""; grep -qxs "$n" "$T/held" && h=" [ignored]"   # IgnorePkg in pacman.conf
         echo "$n $i -> $v$h"; rc=0; done < "$sync"; exit $rc ;;
  -Si) shift; for p in "$@"; do set -- $(awk -v n="$p" '$1 == n' "$sync"); shift 2
         { echo "Name            : $p"; echo "Depends On      : ${*//\~/}"; } | loc; done ;;
  -U) shift; echo "pacman -U $*" >> "$T/calls"
      for f in "$@"; do [[ $f == -* ]] && continue
        b=$(basename "$f"); b=${b%-aarch64.pkg.tar.*}; v=${b##*-}; b=${b%-*}; v=${b##*-}-$v; n=${b%-*}
        grep -v "^$n " "$db" > "$db.n"; echo "$n $v" >> "$db.n"; mv "$db.n" "$db"; done ;;
  *) echo "pacman stand-in: $*" >&2; exit 1 ;;
esac
EOF
cat > "$T/bin/vercmp" <<'EOF'
#!/usr/bin/env python3
import re, sys
def key(v):
    e, _, v = v.rpartition(":")
    v, _, r = v.partition("-")
    num = lambda s: [int(x) for x in re.findall(r"\d+", s)]
    return (int(e or 0), num(v), num(r))
a, b = key(sys.argv[1]), key(sys.argv[2])
print((a > b) - (a < b))
EOF
# The GBM test: Mesa 26.2.4 needs LLVM 23 (libLLVM.so.23.1), as Arch Linux ARM's does.
cat > "$T/bin/gbmtest" <<'EOF'
#!/bin/bash
m=$(awk '$1 == "mesa" { print $2 }' "$T/db"); l=$(awk '$1 == "llvm-libs" { print $2 }' "$T/db")
[[ $m == 1:26.2.4-1 && $l != 23.* ]] && echo "/usr/lib/gbm/dri_gbm.so needs libLLVM.so.23.1 (not installed)"
exit 0
EOF
chmod +x "$T/bin/"*
export T PATH="$T/bin:$PATH" OMACVM_PKG_LOG=$T/pacman.log OMACVM_GBM_TEST=$T/bin/gbmtest \
  OMACVM_GBM_GUARD_DIR=$T/guard OMACVM_PKG_CACHE=$T/cache
vm() {   # the user's VM of 2026-10-06: Mesa 26.2.3 on LLVM 22, a newer package list
  printf '%s\n' "mesa 1:26.2.3-1" "llvm-libs 22.1.8-2" "ffmpeg 2:9.0.2-1" "libva 2.23.0-1" "dkms 3.2.2-1" \
    "make 4.4.1-2" "gcc 15.2.1-1" "python 3.14.0-1" > "$T/db"
  printf '%s\n' "mesa 1:26.2.4-1 llvm-libs" "llvm-libs 23.1.1-1" "ffmpeg 2:9.0.2-2" "libva 2.23.0-1" "dkms 3.2.2-1" \
    "make 4.4.1-2" "gcc 15.2.1-1" "python 3.14.0-1" "python-textual 8.2.8-2 python" "jq 1.8.1-1" \
    "opencl-mesa 1:26.2.4-1 mesa llvm-libs" "lldb 23.1.1-1 ~llvm-libs ~python" > "$T/sync"
  : > "$T/calls"; rm -rf "$T/guard" "$T/cache" "$T/held"; mkdir -p "$T/cache"
}
# The way out as a person can go it: "omacvm apply" is the Mac's (#910).
WAY="Update the system with omarchy update, then Update VM in OmacVM.app (or omacvm apply on the Mac)"
P=src/guest/pkg-add G=src/guest/gbm-guard

vm
out=$("$P" dkms make gcc ffmpeg libva mesa 2>&1); rc=$?
[[ $rc == 0 && ! -s $T/calls && $(awk '$1 == "mesa"' "$T/db") == "mesa 1:26.2.3-1" ]] &&
  pass "all there (the chromium-video case): no pacman -S, Mesa stays 26.2.3" ||
  fail "all there: rc $rc, calls '$(cat "$T/calls")', said '$out'"

vm
out=$("$P" jq python-textual 2>&1); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "pacman -S --noconfirm jq python-textual" ]] &&
  pass "missing ones: only they are installed" || fail "missing ones: rc $rc, calls '$(cat "$T/calls")', said '$out'"

vm
out=$("$P" --asdeps jq 2>&1); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "pacman -S --noconfirm --asdeps jq" ]] && pass "--asdeps passed on" ||
  fail "--asdeps: calls '$(cat "$T/calls")'"

vm
out=$("$P" opencl-mesa 2>&1); rc=$?
[[ $rc == 3 && ! -s $T/calls && $out == *"mesa 1:26.2.3-1 -> 1:26.2.4-1"* && $out == *"llvm-libs 22.1.8-2 -> 23.1.1-1"* && $out == *"$WAY" ]] &&
  pass "a missing package that would update Mesa and LLVM alone: refused, says why" ||
  fail "partial update not refused: rc $rc, calls '$(cat "$T/calls")', said '$out'"

vm
out=$("$P" lldb 2>&1); rc=$?
[[ $rc == 3 && ! -s $T/calls && $out == *"llvm-libs 22.1.8-2 -> 23.1.1-1"* ]] &&
  pass "a missing package built for a newer LLVM (unversioned dependency): refused" ||
  fail "lldb 23 beside LLVM 22: rc $rc, calls '$(cat "$T/calls")', said '$out'"

# pacman's words are translated (Depends On, [installed: ...]); the checks
# must not go blind in a German VM (the boot timer gets the VM's locale).
vm
out=$(LANG=de_CH.UTF-8 LC_ALL= "$P" lldb 2>&1); rc=$?
[[ $rc == 3 && ! -s $T/calls && $out == *"llvm-libs 22.1.8-2 -> 23.1.1-1"* ]] &&
  pass "the same in a German VM: refused" ||
  fail "German locale: rc $rc, calls '$(cat "$T/calls")', said '$out'"

vm; printf '%s\n' "llvm-libs 23.1.1-1" >> "$T/db"; grep -v '^llvm-libs 22' "$T/db" > "$T/db.n"; mv "$T/db.n" "$T/db"
out=$("$P" lldb 2>&1); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "pacman -S --noconfirm lldb" ]] && pass "the same once LLVM is up to date: installed" ||
  fail "lldb with LLVM 23: rc $rc, calls '$(cat "$T/calls")', said '$out'"

# #910: an older copy of an installed package in a lower-priority repo (core's
# expat 2.10.0-1 beside Omarchy's 2.11.0-1) is no update waiting: opencl-mesa,
# which depends on it, installs.
vm; printf '%s\n' "expat 2.11.0-1" > "$T/db"
printf '%s\n' "expat 2.10.0-1" "opencl-mesa 1:26.3.1-3 expat" > "$T/sync"
out=$("$P" opencl-mesa 2>&1); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "pacman -S --noconfirm opencl-mesa" ]] &&
  pass "installed expat newer than the package list's copy (#910): not waiting, opencl-mesa installed" ||
  fail "#910 older copy in the list: rc $rc, calls '$(cat "$T/calls")', said '$out'"

# The other way: a real waiting update beside the older copy is still refused,
# and only it is named.
vm; printf '%s\n' "expat 2.11.0-1" "llvm-libs 22.1.8-2" > "$T/db"
printf '%s\n' "expat 2.10.0-1" "llvm-libs 23.1.1-1" "newpkg 1.0-1 expat llvm-libs" > "$T/sync"
out=$("$P" newpkg 2>&1); rc=$?
[[ $rc == 3 && ! -s $T/calls && $out == *"llvm-libs 22.1.8-2 -> 23.1.1-1"* && $out != *expat* ]] &&
  pass "an older copy beside a waiting update: refused for the waiting one only (#910)" ||
  fail "#910 mixed: rc $rc, calls '$(cat "$T/calls")', said '$out'"

# A package held back in pacman.conf (IgnorePkg): pacman -Qu lists it with
# "[ignored]" at the end. Still a partial update, but no omarchy update clears
# it: exit 1 (not 3, which runs one), and it names the package to let go.
vm; printf '%s\n' "expat 2.10.0-1" >> "$T/db"; printf '%s\n' "expat" > "$T/held"
printf '%s\n' "expat 2.11.0-1" "newpkg 1.0-1 ~expat" >> "$T/sync"
out=$("$P" newpkg 2>&1); rc=$?
[[ $rc == 1 && ! -s $T/calls && $out == *"(expat 2.10.0-1 -> 2.11.0-1), and expat is held back"*"IgnorePkg"* && $out != *"[ignored]"* ]] &&
  pass "it uses a package held back with IgnorePkg: refused, names it, no 'full update first'" ||
  fail "held package: rc $rc, calls '$(cat "$T/calls")', said '$out'"
vm; printf '%s\n' "llvm-libs" > "$T/held"
out=$("$P" opencl-mesa 2>&1); rc=$?
[[ $rc == 1 && ! -s $T/calls && $out == *"it needs a newer version of llvm-libs, which is held back"*"IgnorePkg"* && $out != *"does not find"* ]] &&
  pass "it needs a newer version of one held back: says that, not 'pacman does not find them'" ||
  fail "newer held package: rc $rc, calls '$(cat "$T/calls")', said '$out'"
vm; printf '%s\n' "mesa" > "$T/held"
out=$("$P" lldb 2>&1); rc=$?
[[ $rc == 3 && $out == *"$WAY" && $out != *"held back"* ]] && pass "... another package held back: nothing to do with it" ||
  fail "another package held: rc $rc, said '$out'"

# --why (omacvm check's rows): the same answer, nothing installed, marked or logged.
vm; printf 'log\n' > "$T/pacman.log"; cp "$T/db" "$T/db.before"
out=$("$P" --why lldb 2>&1); rc=$?
[[ $rc == 3 && $out == *"llvm-libs 22.1.8-2 -> 23.1.1-1"*"$WAY" ]] || fail "--why, a partial update: rc $rc, said '$out'"
out=$("$P" --why jq dkms 2>&1); rc2=$?
[[ $rc2 == 0 && -z $out ]] || fail "--why, nothing in the way: rc $rc2, said '$out'"
out=$("$P" --why no-such-package 2>&1); rc3=$?
[[ $rc3 == 1 && $out == *"does not find"* ]] || fail "--why, unknown: rc $rc3, said '$out'"
[[ $rc$rc2$rc3 == 301 && ! -s $T/calls && $(cat "$T/pacman.log") == log ]] && cmp -s "$T/db" "$T/db.before" &&
  pass "--why: says what is in the way (3, 0, 1), changes and logs nothing" ||
  fail "--why: rc $rc $rc2 $rc3, calls '$(cat "$T/calls")', log '$(cat "$T/pacman.log")'"

# A package list older than the mirrors (a fresh prebuilt VM a day later): the
# downloads are 404s; it says to update the system, not just "pacman failed".
vm; : > "$T/mirrors-gone"
out=$("$P" jq 2>&1); rc=$?; rm -f "$T/mirrors-gone"
[[ $rc == 3 && $out == *"older than the mirrors"*"$WAY" && $(grep -c "error: 404" "$T/pacman.log") -ge 1 ]] &&
  pass "mirrors no longer have the listed versions: says to update the system, log kept" ||
  fail "stale package list: rc $rc, said '$out'"

vm
out=$("$P" no-such-package 2>&1); rc=$?
[[ $rc == 1 && ! -s $T/calls && $out == *"does not find"* ]] && pass "unknown package: one line, nothing installed" ||
  fail "unknown package: rc $rc, said '$out'"

# gbm-guard: an install that updated Mesa alone is undone from the cache.
vm; : > "$T/cache/mesa-1:26.2.3-1-aarch64.pkg.tar.xz"; : > "$T/cache/mesa-1:26.2.3-1-aarch64.pkg.tar.xz.sig"
"$G" begin
echo "mesa 1:26.2.4-1" > "$T/db.n"; grep -v '^mesa ' "$T/db" >> "$T/db.n"; mv "$T/db.n" "$T/db"   # what pacman -S --needed did
[[ $("$G" test) == *"libLLVM.so.23.1"* ]] && pass "test: sees the broken GBM" || fail "test does not see it"
out=$("$G" end 2>&1); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "pacman -U --noconfirm $T/cache/mesa-1:26.2.3-1-aarch64.pkg.tar.xz" &&
   $(awk '$1 == "mesa"' "$T/db") == "mesa 1:26.2.3-1" && $out == *"graphics work again"* ]] &&
  pass "end: Mesa put back to 26.2.3 from the cache, GBM opens again" ||
  fail "end: rc $rc, calls '$(cat "$T/calls")', said '$out'"

vm; "$G" begin
echo "mesa 1:26.2.4-1" > "$T/db.n"; grep -v '^mesa ' "$T/db" >> "$T/db.n"; mv "$T/db.n" "$T/db"
out=$("$G" end 2>&1); rc=$?
[[ $rc == 1 && ! -s $T/calls && $out == *"not in the package cache: mesa-1:26.2.3-1"* && $out == *"Do not restart"* ]] &&
  pass "end: old package not in the cache: fails, says how to recover" || fail "end without cache: rc $rc, said '$out'"

vm; "$G" begin
out=$("$G" end 2>&1); rc=$?
[[ $rc == 0 && -z $out && ! -s $T/calls && ! -e $T/guard ]] && pass "end: nothing changed: silent" || fail "end, no change: rc $rc, said '$out'"

vm; echo "mesa 1:26.2.4-1" > "$T/db.n"; grep -v '^mesa ' "$T/db" >> "$T/db.n"; mv "$T/db.n" "$T/db"
"$G" begin; out=$("$G" end 2>&1); rc=$?
[[ $rc == 0 && ! -s $T/calls && $out == *"so before this install"* ]] && pass "end: broken before the install: says so, undoes nothing" ||
  fail "end, broken before: rc $rc, said '$out'"

# A full update (Mesa and LLVM together) is fine for the test.
vm; printf '%s\n' "mesa 1:26.2.4-1" "llvm-libs 23.1.1-1" > "$T/db"
[[ $("$G" test) == "GBM opens" ]] && pass "test: Mesa 26.2.4 with LLVM 23 opens" || fail "test: full update said broken"

# guest/system-update: omarchy update (a stand-in here: the whole system to the
# mirrors' versions), then the GBM test. Exit 0 / 1 not updated / 2 graphics broken.
cat > "$T/bin/omarchy-update" <<'EOF'
#!/bin/bash
echo "omarchy update $*" >> "$T/calls"
[[ -e $T/update-fails ]] && { echo "error: failed to synchronize all databases"; exit 1; }
# Omarchy asks this even with -y (omarchy-update-orphan-pkgs in a terminal).
if [[ -e $T/orphans ]]; then
  gum style "Orphan system packages"
  if gum confirm --default=false "Remove 1 orphaned package(s)?"; then echo removed >> "$T/calls"; else echo kept >> "$T/calls"; fi
fi
# Shown, not asked: they must not wait or fail the update.
if [[ -e $T/pages ]]; then
  gum pager "Release notes" >> "$T/calls" || exit 1
  printf 'a,b\n1,2\n' | gum table || exit 1
  gum input --placeholder "Name" && echo answered >> "$T/calls"
fi
[[ -e $T/update-hangs ]] && exec sleep 20
[[ -e $T/update-slow ]] && sleep 1
[[ -e $T/sudoers-seen ]] && ls "$T/etc/sudoers.d" >> "$T/calls" 2>&1
[[ -e $T/mirror ]] && cp "$T/mirror" "$T/sync"
[[ -e $T/mirrors-behind ]] || rm -f "$T/mirrors-gone"
awk 'NR == FNR { v[$1] = $2; next } { print $1, ($1 in v) ? v[$1] : $2 }' "$T/sync" "$T/db" > "$T/db.n"; mv "$T/db.n" "$T/db"
if [[ -e $T/update-mesa-only ]]; then
  grep -v '^llvm-libs ' "$T/db" > "$T/db.n"; echo "llvm-libs 22.1.8-2" >> "$T/db.n"; mv "$T/db.n" "$T/db"
fi
# An Omarchy migration that installs a package (one of the driver's build tools).
[[ -e $T/update-adds ]] && echo "meson 1.9.0-1" >> "$T/db"
exit 0
EOF
chmod +x "$T/bin/omarchy-update"
# Stand-in gum: says yes to every question.
printf '#!/bin/bash\necho "gum $*" >> "$T/calls"\n' > "$T/bin/gum"; chmod +x "$T/bin/gum"
# flock(1) is Linux's; on the Mac a stand-in with the same lock (flock(2) on the fd).
if ! command -v flock >/dev/null; then
  printf '%s\n' '#!/usr/bin/env python3' 'import fcntl, sys' \
    'try: fcntl.flock(int(sys.argv[-1]), fcntl.LOCK_EX | (fcntl.LOCK_NB if "-n" in sys.argv else 0))' \
    'except OSError: sys.exit(1)' > "$T/bin/flock"
  chmod +x "$T/bin/flock"
fi
S=src/guest/system-update
export OMACVM_SYSTEM_UPDATE_RUN="omarchy-update -y" OMACVM_SYSTEM_UPDATE_LOG=$T/system-update.log \
  OMACVM_SYSTEM_UPDATE_DIR=$T/system-update-run OMACVM_SYSTEM_UPDATE_LOCK=$T/system-update.lock

vm; "$G" begin
out=$("$S" 2>&1); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "omarchy update -y" && $(awk '$1 == "mesa"' "$T/db") == "mesa 1:26.2.4-1" &&
   $out == *"up to date (GBM opens;"* ]] && pass "system-update: omarchy update -y, then the GBM test" ||
  fail "system-update: rc $rc, calls '$(cat "$T/calls")', said '$out'"
out=$("$G" end 2>&1); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "omarchy update -y" ]] && pass "system-update inside an install: end keeps the update" ||
  fail "end after a system update: rc $rc, calls '$(cat "$T/calls")', said '$out'"

# A move to Omarchy 4.5 stopped before its package switch was done
# (guest/omarchy-move.sh pending): no package changes, else a switch Resume
# can finish becomes one only Undo can (src/tests/omarchy-move.sh: when).
mkdir -p "$T/mv"; echo interrupted > "$T/mv/state"; echo commit > "$T/mv/phase"; echo download > "$T/mv/phase-done"
: > "$T/mv/commit-started"
vm; out=$(OMACVM_MOVE_DIR=$T/mv "$S" 2>&1); rc=$?
[[ $rc == 1 && ! -s $T/calls && $out == *"not updated: the move to Omarchy 4.5 is not finished"* ]] &&
  pass "system-update while the move's switch is not done: not updated, says why" ||
  fail "system-update, move pending: rc $rc, calls '$(cat "$T/calls")', said '$out'"
vm; out=$(OMACVM_MOVE_DIR=$T/mv "$P" jq 2>&1); rc=$?
[[ $rc == 1 && ! -s $T/calls && $out == *"jq not installed: the move to Omarchy 4.5 is not finished"* ]] &&
  pass "pkg-add while the move's switch is not done: nothing installed, says why" ||
  fail "pkg-add, move pending: rc $rc, calls '$(cat "$T/calls")', said '$out'"
# Keep This Disk (omarchy-move.sh keep, told by apply) on that switch: refused
# (the VM is between 4.0 and 4.5), so they still change nothing.
krc=0; OMACVM_MOVE_DIR=$T/mv src/guest/omarchy-move.sh keep >/dev/null 2>&1 || krc=$?
vm; out=$(OMACVM_MOVE_DIR=$T/mv "$S" 2>&1); rc=$?
[[ $krc == 3 && ! -e $T/mv/kept && $rc == 1 && ! -s $T/calls && $out == *"not updated: the move to Omarchy 4.5 is not finished"* ]] &&
  pass "Keep on a switch not done: refused (3), system-update still not updated" ||
  fail "keep, switch not done: keep $krc, system-update rc $rc, calls '$(cat "$T/calls")', said '$out'"
: > "$T/mv/commit-done"
# Kept once the switch is done: the move is over here; system-update as always.
krc=0; OMACVM_MOVE_DIR=$T/mv src/guest/omarchy-move.sh keep >/dev/null 2>&1 || krc=$?
vm; out=$(OMACVM_MOVE_DIR=$T/mv "$S" 2>&1); rc=$?
[[ $krc == 0 && -e $T/mv/kept && $rc == 0 && $(cat "$T/calls") == "omarchy update -y" ]] &&
  pass "Keep after the switch: kept, system-update updates" ||
  fail "keep after the switch: keep $krc, system-update rc $rc, calls '$(cat "$T/calls")', said '$out'"
vm; out=$(OMACVM_MOVE_DIR=$T/mv "$P" jq 2>&1); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "pacman -S --noconfirm jq" ]] && pass "pkg-add after the move's switch: as always" ||
  fail "pkg-add after the switch: rc $rc, calls '$(cat "$T/calls")', said '$out'"
rm -rf "$T/mv"

vm; : > "$T/update-fails"
out=$("$S" 2>&1); rc=$?; rm -f "$T/update-fails"
[[ $rc == 1 && $out == *"omarchy update stopped (exit 1"* && $(awk '$1 == "mesa"' "$T/db") == "mesa 1:26.2.3-1" ]] &&
  pass "system-update: the update fails: exit 1, says so" || fail "system-update fails: rc $rc, said '$out'"

vm; : > "$T/update-mesa-only"
out=$("$S" 2>&1); rc=$?; rm -f "$T/update-mesa-only"
[[ $rc == 2 && $out == *"libLLVM.so.23.1"*"do not restart"* ]] && pass "system-update: graphics broken after it: exit 2, do not restart" ||
  fail "system-update, GBM broken: rc $rc, said '$out'"

vm; : > "$T/orphans"
out=$("$S" 2>&1); rc=$?; rm -f "$T/orphans"
[[ $rc == 0 && $(tr '\n' ' ' < "$T/calls") == "omarchy update -y gum style Orphan system packages kept " && ! -e $T/system-update-run ]] &&
  pass "system-update: nobody to answer: a question gets no, the rest is gum" ||
  fail "system-update, a question: rc $rc, calls '$(tr '\n' ' ' < "$T/calls")', said '$out'"

vm; : > "$T/pages"
out=$("$S" 2>&1); rc=$?; rm -f "$T/pages"
[[ $rc == 0 && $(tr '\n' ' ' < "$T/calls") == "omarchy update -y Release notes gum table --print " ]] &&
  pass "system-update: a pager or table is printed without waiting, input gets no answer" ||
  fail "system-update, pager/table: rc $rc, calls '$(tr '\n' ' ' < "$T/calls")', said '$out'"

# One at a time: a second run while the first holds the lock stops at once,
# without touching the first one's helpers.
vm; mkdir -p "$T/system-update-run"; : > "$T/system-update-run/rc"
exec 8>>"$T/system-update.lock"; flock -n 8
out=$("$S" 2>&1); rc=$?
exec 8>&-
[[ $rc == 1 && $out == *"an update runs already"* && ! -s $T/calls && -e $T/system-update-run/rc ]] &&
  pass "system-update: a second run at the same time stops, the first one's files stay" ||
  fail "system-update, two at once: rc $rc, calls '$(cat "$T/calls")', said '$out'"
rm -rf "$T/system-update-run"

# The unit's way (the tests above skip it): systemd, visudo, getent and pgrep
# are stand-ins, the script's /etc, /run and pacman paths are under $T.
U=$T/unit; rm -rf "$U" "$T/etc" "$T/run" "$T/pacman" "$T/home"
mkdir -p "$U/guest" "$T/etc/sudoers.d" "$T/etc/tmpfiles.d" "$T/etc/omacvm" "$T/run/user/$(id -u)/hypr/sig1" \
  "$T/pacman" "$T/home/.local/share/omarchy/bin"
sed -e "s#/etc/#$T/etc/#g" -e "s#/run/#$T/run/#g" -e "s#/var/lib/pacman/#$T/pacman/#g" \
  -e 's/sleep 5$/sleep 0.1/' -e 's/sleep 5;/sleep 0.1;/' -e '/(( EUID == 0 )) ||/d' "$S" > "$U/guest/system-update"
cp "$G" "$U/guest/"; chmod +x "$U/guest/"*
# Omarchy's own steps before its work: omarchy update runs itself again
# through script(1), which starts $SHELL -c, and 4.5 refuses an OMARCHY_PATH
# that is not the command's checkout (omarchy-update-stay-awake).
cat > "$T/home/.local/share/omarchy/bin/omarchy-update" <<'EOF2'
#!/bin/bash
if [[ -z ${OMARCHY_UPDATE_LOGGED:-} ]]; then
  OMARCHY_UPDATE_LOGGED=1 exec "${SHELL:-/bin/sh}" -c "$(printf '%q ' "$0" "$@")"
fi
if [[ ${OMARCHY_PATH:-} != "$(cd "${0%/*}/.." && pwd -P)" ]]; then
  echo "OMARCHY_PATH does not match this Omarchy command." >&2; echo; echo "Something went wrong during the update!"; exit 1
fi
exec "$T/bin/omarchy-update" "$@"
EOF2
chmod +x "$T/home/.local/share/omarchy/bin/omarchy-update"
echo "OMACVM_USER=$(id -un)" > "$T/etc/omacvm/env"
# The user's login shell: $T/login-shell, else bash.
printf '#!/bin/bash\necho "$(id -un):x:$(id -u):$(id -g)::$T/home:$(cat "$T/login-shell" 2>/dev/null || echo /bin/bash)"\n' > "$T/bin/getent"
# A login shell whose startup file sets OMARCHY_PATH to another checkout (a
# line in zsh's .zshenv or fish's config.fish, #742).
printf '#!/bin/bash\nexport OMARCHY_PATH=$T/home/omarchy-4.0\nexec /bin/bash "$@"\n' > "$T/bin/login-sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/visudo"
printf '#!/bin/bash\n[[ -e $T/pacman-running ]] || exit 1\n[[ $1 != -ax ]] || echo "4242 pacman -S jq"\n' > "$T/bin/pgrep"
# The unit is a background job; its -p and -E names go to $T/units.
cat > "$T/bin/systemd-run" <<'EOF2'
#!/bin/bash
# The session held for the update: noted, and the user's bus appears.
if [[ " $* " == *" --unit=omacvm-system-update-session "* ]]; then
  echo "session: $*" >> "$T/units"; mkdir -p "$T/run/user/$(id -u)"; : > "$T/run/user/$(id -u)/bus"; exit 0
fi
# systemd sets SHELL to the user's login shell for User=; -E comes after (wins).
envs=("SHELL=$(getent passwd "$(id -un)" | cut -d: -f7)") posts=() out=/dev/null
while (( $# )); do
  case $1 in
    --quiet|--unit=*|--uid=*|--gid=*) shift ;;
    -p) echo "-p $2" >> "$T/units"
        case $2 in ExecStopPost=*) p=${2#ExecStopPost=+}; posts+=("${p//\/usr\/bin\/systemctl/systemctl}") ;; StandardOutput=append:*) out=${2#StandardOutput=append:} ;; esac
        shift 2 ;;
    -E) echo "-E ${2%%=*}" >> "$T/units"; [[ $2 == PATH=* ]] && envs+=("$2:/bin") || envs+=("$2"); shift 2 ;;
    *) break ;;
  esac
done
# shellcheck disable=SC2086 # the stop command and its words
( env "${envs[@]}" "$@" >>"$out" 2>&1 & echo $! > "$T/unit.cmd"; wait $!; for c in "${posts[@]}"; do $c; done ) >/dev/null 2>&1 </dev/null 9>&- &
echo $! > "$T/unit.pid"
EOF2
cat > "$T/bin/systemctl" <<'EOF2'
#!/bin/bash
alive() { [[ -s $T/unit.pid ]] && kill -0 "$(cat "$T/unit.pid")" 2>/dev/null; }
echo "systemctl $*" >> "$T/units"
# The update re-executes systemd: away for the first queries while it runs.
if [[ $1 == is-active || $1 == show ]] && [[ -e $T/bus-away && -s $T/unit.pid ]] && (( $(wc -l < "$T/bus-away") < 3 )); then
  echo x >> "$T/bus-away"; echo "Failed to connect to system scope bus via local transport: Connection refused" >&2; exit 1
fi
case $1 in
  is-active) alive; exit ;;
  show) if alive; then echo active; else echo inactive; fi ;;
  stop) [[ $2 == omacvm-system-update ]] || exit 0   # the session held for it: nothing runs here
        if alive; then c=$(cat "$T/unit.cmd"); kill $c $(/usr/bin/pgrep -P "$c"); while alive; do sleep 0.1; done; fi ;;
esac
exit 0
EOF2
chmod +x "$T/bin/"*
unit() {   # [VAR=VALUE]...: the script ($SU, else system-update), no unit before it
  : > "$T/units"; rm -f "$T/unit.pid" "$T/unit.cmd"
  env -u OMACVM_SYSTEM_UPDATE_RUN -u OMACVM_SYSTEM_UPDATE_DIR -u OMACVM_SYSTEM_UPDATE_LOCK "$@" "${SU:-$U/guest/system-update}" 2>&1
}
left() { find "$T/etc/sudoers.d" "$T/etc/tmpfiles.d" -type f; ls -d "$T/run/omacvm-system-update" 2>/dev/null; }

vm; : > "$T/sudoers-seen"; : > "$T/orphans"
out=$(unit); rc=$?; rm -f "$T/sudoers-seen" "$T/orphans"
[[ $rc == 0 && $(tr '\n' ' ' < "$T/calls") == "omarchy update -y gum style Orphan system packages kept zz-omacvm-update " &&
   -z $(left) && $(grep -c '== omarchy update exit 0' "$T/system-update.log") -ge 1 &&
   $(grep -c -e '-p RuntimeMaxSec=2400' -e '-p KillSignal=SIGINT' -e '-E HYPRLAND_INSTANCE_SIGNATURE' -e '-E GUM_CONFIRM_TIMEOUT' "$T/units") == 4 &&
   $(grep -c '^-E SHELL$' "$T/units") == 1 &&
   $out == *"up to date"* ]] &&
  pass "system-update unit: sudo only while it runs, a time limit, the session's Hyprland, its exit status" ||
  fail "system-update unit: rc $rc, calls '$(tr '\n' ' ' < "$T/calls")', left '$(left)', units '$(tr '\n' ' ' < "$T/units")', said '$out'"
# The user's systemd for the whole update: a login session held while it runs (Omarchy 4.5's migrations and its
# update state need it; one that had just ended went away in the middle), the update gets its bus, the session ends.
[[ $(grep -c '^session: .*--uid=.*-p PAMName=login .*sleep infinity' "$T/units") == 1 &&
   $(grep -c -e '^-E XDG_RUNTIME_DIR' -e '^-E DBUS_SESSION_BUS_ADDRESS' "$T/units") == 2 &&
   $(grep -c '^systemctl stop omacvm-system-update-session' "$T/units") -ge 1 &&
   $(grep -c '^-p ExecStopPost=+/usr/bin/systemctl stop --no-block omacvm-system-update-session' "$T/units") == 1 ]] &&
  pass "system-update unit: a session of the user's held while omarchy update runs (its bus, its runtime folder), ended after" ||
  fail "system-update unit, the user's session: units '$(tr '\n' ' ' < "$T/units")'"

# The user's login shell sets OMARCHY_PATH (#742): the update runs under
# bash, so Omarchy sees OmacVM's. Without -E SHELL the same VM fails as #742's did.
vm; echo "$T/bin/login-sh" > "$T/login-shell"
out=$(unit); rc=$?
[[ $rc == 0 && $(cat "$T/calls") == "omarchy update -y" && $(grep -c 'does not match' "$T/system-update.log") == 0 ]] &&
  pass "system-update unit: a login shell that sets OMARCHY_PATH (#742): omarchy update runs under bash, updated" ||
  fail "system-update unit, login shell sets OMARCHY_PATH: rc $rc, calls '$(cat "$T/calls")', said '$out'"
sed 's/ -E SHELL=[^ ]*//' "$U/guest/system-update" > "$U/guest/system-update-742"; chmod +x "$U/guest/system-update-742"
vm; : > "$T/system-update.log"
out=$(SU=$U/guest/system-update-742 unit); rc=$?
[[ $(grep -c 'SHELL=' "$U/guest/system-update-742") == 0 && $rc == 1 && ! -s $T/calls &&
   $(grep -c '^OMARCHY_PATH does not match this Omarchy command.$' "$T/system-update.log") == 1 ]] &&
  pass "the same without -E SHELL: omarchy update refuses as in #742's log (the test sees the bug)" ||
  fail "without -E SHELL: rc $rc, calls '$(cat "$T/calls")', log '$(tr '\n' ' ' < "$T/system-update.log")'"
rm -f "$T/login-shell" "$U/guest/system-update-742"

vm; : > "$T/bus-away"; : > "$T/update-slow"
out=$(unit); rc=$?; rm -f "$T/update-slow"
[[ $rc == 0 && $(wc -l < "$T/bus-away") -ge 3 && $(grep -c '== omarchy update exit 0' "$T/system-update.log") -ge 1 &&
   $(awk '$1 == "mesa"' "$T/db") == "mesa 1:26.2.4-1" && $out == *"up to date"* ]] &&
  pass "system-update unit: systemd away for a moment (re-executed by the update): waits, never cuts it off" ||
  fail "system-update, systemd away: rc $rc, bus '$(wc -l < "$T/bus-away")', units '$(tr '\n' ' ' < "$T/units")', said '$out'"
rm -f "$T/bus-away"

vm; : > "$T/pacman/db.lck"; : > "$T/pacman-running"
( sleep 1; rm -f "$T/pacman/db.lck" "$T/pacman-running" ) &
out=$(unit); rc=$?
wait
[[ $rc == 0 && $out == *"waiting for pacman (4242 pacman -S jq)"*"up to date"* ]] &&
  pass "system-update: waits for a pacman that holds the lock (Omarchy's check after login)" ||
  fail "system-update, pacman busy: rc $rc, said '$out'"

vm; : > "$T/pacman/db.lck"
out=$(unit); rc=$?
[[ $rc == 0 && ! -e $T/pacman/db.lck && $out != *"waiting for pacman"* ]] &&
  pass "system-update: a pacman lock without pacman (cut off) is removed" ||
  fail "system-update, stale lock: rc $rc, said '$out'"

vm; : > "$T/update-hangs"
out=$(unit OMACVM_SYSTEM_UPDATE_STALL=1); rc=$?; rm -f "$T/update-hangs"
[[ $rc == 1 && $out == *"shows nothing new"*"stopped before its end"* && -z $(left) &&
   $(grep -c '^systemctl stop' "$T/units") -ge 1 && $(awk '$1 == "mesa"' "$T/db") == "mesa 1:26.2.3-1" ]] &&
  pass "system-update: an update that waits for an answer is stopped, sudo goes with it" ||
  fail "system-update, stuck: rc $rc, left '$(left)', units '$(tr '\n' ' ' < "$T/units")', said '$out'"
rm -f "$T/bin/getent" "$T/bin/visudo" "$T/bin/pgrep" "$T/bin/systemd-run" "$T/bin/systemctl"

# Graphics -> Vulkan on a prebuilt VM a day after its image (air-notch F4):
# its package list names versions the mirrors no longer have, so the Venus
# driver's build tools 404. omacvm graphics (OMACVM_SYSTEM_UPDATE_OK, after
# asking) updates the whole system first, then builds; omacvm apply and the
# boot timer never update: exit 4.
V=$T/vm/app/guest/venus; rm -rf "$T/vm"; mkdir -p "$V"
cp -R src/app/guest/venus/. "$V/"
sed -e "s#/var/log/#$T/#" -e '/^(( EUID == 0 )) ||/d' src/app/guest/venus/vulkan-virtio.sh > "$V/vulkan-virtio.sh"
ours=$(cd "$V" && bash -c 'source ./PKGBUILD && echo "$epoch:$pkgver-$pkgrel"')
printf '#!/bin/bash\nexit 0\n' > "$T/bin/chown"
printf '#!/bin/bash\nwhile [[ $1 != -- ]]; do shift; done; shift; exec "$@"\n' > "$T/bin/runuser"
printf '#!/bin/bash\n: > "$PKGDEST/omacvm-vulkan-virtio-%s-aarch64.pkg.tar.zst"\n' "$ours" > "$T/bin/makepkg"
chmod +x "$T/bin/"*
tools=$(cd "$V" && bash -c 'source ./PKGBUILD; printf "%s\n" base-devel "${depends[@]}" "${makedepends[@]}"' | sort -u)
prebuilt() {   # VERSION of the distro's vulkan-virtio on the mirrors. Installed = package list = the image's
  vm; rm -f "$T/mirrors-gone" "$T/mirror"
  printf '%s\n' "mesa 1:26.2.3-1 llvm-libs" "llvm-libs 22.1.8-2" "vulkan-virtio 1:26.2.3-1" > "$T/sync"
  for t in $tools; do
    if [[ $t == vulkan-mesa-implicit-layers ]]; then echo "$t 1:26.2.3-1"; else echo "$t 1.0-1"; fi
  done >> "$T/sync"
  grep -vE '^(mesa|llvm-libs|vulkan-virtio|vulkan-mesa-implicit-layers) ' "$T/sync" > "$T/mirror"
  printf '%s\n' "mesa 1:26.2.4-1 llvm-libs" "llvm-libs 23.1.1-1" "vulkan-virtio 1:${1:-26.2.3}-1" \
    "vulkan-mesa-implicit-layers 1:26.2.4-1" >> "$T/mirror"
  [[ -n ${1:-} ]] && echo "vulkan-virtio 1:26.2.3-1" >> "$T/db"
  : > "$T/mirrors-gone"
}
vv() {   # PROBE ARGS...
  local probe=$1; shift
  OMACVM_PKG_ADD=$PWD/$P OMACVM_SYSTEM_UPDATE=$PWD/$S OMACVM_VENUS_PROBE=$probe \
    OMACVM_MESA_ICD=$T/none.json OMACVM_VENUS_LIB=$T/none.so "$V/vulkan-virtio.sh" "$@" 2>&1
}
OFF="venus=0 blob_alignment=0"
meson() { awk '$1 == "meson"' "$T/db"; }

prebuilt
out=$(vv "$OFF" --want); rc=$?
[[ $rc == 4 && $(grep -c 'omarchy update' "$T/calls") == 0 && $(grep -c 'pacman -U\|pacman -Rns' "$T/calls") == 0 &&
   $out == *"older than the mirrors"*"needs a full update first"* ]] &&
  pass "omacvm apply, old package list: no system update, exit 4, says why" ||
  fail "apply on a stale prebuilt VM: rc $rc, calls '$(cat "$T/calls")', said '$out'"

prebuilt
out=$(OMACVM_SYSTEM_UPDATE_OK=1 vv "$OFF" --want); rc=$?
c=$(cut -d' ' -f1-3 "$T/calls" | uniq | tr '\n' ',')
[[ $rc == 0 && $c == "pacman -S --noconfirm,omarchy update -y,pacman -S --noconfirm,pacman -U --noconfirm,pacman -Rns --noconfirm," &&
   $(awk '$1 == "omacvm-vulkan-virtio"' "$T/db") == "omacvm-vulkan-virtio $ours" && $(awk '$1 == "mesa"' "$T/db") == "mesa 1:26.2.4-1" &&
   $out == *"updating the whole system first"*"up to date"*"building"*"ready for the VM's next start"* &&
   $out != *"Update the system with omarchy update"* ]] &&
  pass "Graphics Vulkan, old package list: system updated, then the driver built" ||
  fail "Vulkan on a stale prebuilt VM: rc $rc, calls '$c', said '$out'"
rm_=$(grep 'pacman -Rns' "$T/calls")
[[ $rm_ == *meson* && $rm_ != *vulkan-mesa-implicit-layers* && -n $(awk '$1 == "vulkan-mesa-implicit-layers"' "$T/db") &&
   $out != *"build tools left installed"* ]] && pass "... build tools removed after, the driver's own dependencies kept" ||
  fail "removal after the build: '$rm_', said '$out'"
[[ -z $(grep -E 'pacman -Sy|pacman -S .*(mesa|llvm-libs)( |$)' "$T/calls") ]] && pass "... and never pacman -Sy or Mesa alone" ||
  fail "partial update: $(cat "$T/calls")"

# What the update installed itself (an Omarchy migration) is never removed after.
prebuilt 26.2.4; : > "$T/update-adds"
out=$(OMACVM_SYSTEM_UPDATE_OK=1 vv "$OFF" --want); rc=$?
[[ $rc == 0 && $(awk '$1 == "omacvm-vulkan-virtio"' "$T/db") == "omacvm-vulkan-virtio $ours" && -n $(meson) &&
   $(grep 'pacman -Rns' "$T/calls") != *meson* ]] &&
  pass "the update brings the distro's 26.2.4 and meson: ours built (WebGPU), meson stays" ||
  fail "update with 26.2.4 and meson: rc $rc, calls '$(cat "$T/calls")', said '$out'"

prebuilt 26.2.5
out=$(OMACVM_SYSTEM_UPDATE_OK=1 vv "$OFF" --want); rc=$?
[[ $rc == 0 && $(grep -c 'pacman -U\|pacman -Rns' "$T/calls") == 0 && $(awk '$1 == "vulkan-virtio"' "$T/db") == "vulkan-virtio 1:26.2.5-1" &&
   -n $(meson) && $out == *"nothing to build"* ]] && pass "the update brings a newer distro driver: no build, nothing removed" ||
  fail "update with the distro's 26.2.5: rc $rc, calls '$(cat "$T/calls")', said '$out'"
rm -f "$T/update-adds"

prebuilt; : > "$T/update-fails"
out=$(OMACVM_SYSTEM_UPDATE_OK=1 vv "$OFF" --want); rc=$?; rm -f "$T/update-fails"
[[ $rc == 1 && $(grep -c 'pacman -U\|pacman -Rns' "$T/calls") == 0 && $out == *"not built: the VM's system update did not go through"* ]] &&
  pass "the update fails: stops with the reason, nothing built or removed" ||
  fail "update fails: rc $rc, calls '$(cat "$T/calls")', said '$out'"

prebuilt; : > "$T/update-mesa-only"; : > "$T/update-adds"
out=$(OMACVM_SYSTEM_UPDATE_OK=1 vv "$OFF" --want); rc=$?; rm -f "$T/update-mesa-only" "$T/update-adds"
[[ $rc == 3 && $(grep -c 'pacman -U\|pacman -Rns' "$T/calls") == 0 && -n $(meson) && $out == *"do not restart"* ]] &&
  pass "updated, but GBM broken: exit 3 (do not restart), nothing built or removed" ||
  fail "update breaks GBM: rc $rc, calls '$(cat "$T/calls")', said '$out'"

prebuilt; : > "$T/mirrors-behind"
out=$(OMACVM_SYSTEM_UPDATE_OK=1 vv "$OFF" --want); rc=$?; rm -f "$T/mirrors-behind"
[[ $rc == 1 && $(grep -c 'omarchy update' "$T/calls") == 1 && $out == *"even after the update"* && $out != *"Update the system with"* ]] &&
  pass "tools still 404 after the update: says so, not 'omarchy update' again" ||
  fail "mirrors behind: rc $rc, calls '$(cat "$T/calls")', said '$out'"

prebuilt
out=$(vv "venus=1 blob_alignment=16384"); rc=$?
[[ $rc == 4 && $(grep -c 'omarchy update' "$T/calls") == 0 && $out == *"older than the mirrors"*"omarchy update"* ]] &&
  pass "boot timer (no --want): no system update on its own, says what to do" ||
  fail "boot timer, stale list: rc $rc, calls '$(cat "$T/calls")', said '$out'"

# prebuilt/guest/first-update: a VM fresh from a prebuilt image is brought up
# to date once, before apply installs anything (2026-10-19: WebGPU and GPU
# compute could not install opencl-mesa on a VM from the 11-day-old 3.0.8 image).
FU=src/prebuilt/guest/first-update
printf '#!/bin/bash\necho "omarchy-targets $*" >> "$T/calls"\n' > "$T/bin/omarchy-targets"; chmod +x "$T/bin/omarchy-targets"
mkdir -p "$T/modules/$(uname -r)/kernel"
export OMACVM_OMARCHY_TARGETS=$T/bin/omarchy-targets OMACVM_SYSTEM_UPDATE=$PWD/$S OMACVM_MODULES=$T/modules
export OMACVM_ARM_PACKAGE_SOURCES=$T/arm-package-sources.sh OMACVM_PREBUILT_KEYRING=$T/no-keyring-request
: > "$OMACVM_ARM_PACKAGE_SOURCES"   # omarchy-mac 4.0's file (an Omarchy 4.5 image has none)
image() {   # the image's system and package list; the mirrors have moved on (404s)
  vm; grep -vE '^(opencl-mesa|lldb) ' "$T/sync" | sed 's/^mesa 1:26.2.4-1/mesa 1:26.2.3-1/; s/^llvm-libs 23.1.1-1/llvm-libs 22.1.8-2/' > "$T/sync.n"
  printf '%s\n' "opencl-mesa 1:26.2.3-1 mesa llvm-libs" "clinfo 3.0.25-1" >> "$T/sync.n"; mv "$T/sync.n" "$T/sync"
  { cat "$T/sync"; } | sed 's/^opencl-mesa 1:26.2.3-1/opencl-mesa 1:26.2.4-1/; s/^mesa 1:26.2.3-1/mesa 1:26.2.4-1/; s/^llvm-libs 22.1.8-2/llvm-libs 23.1.1-1/' > "$T/mirror"
  : > "$T/mirrors-gone"
}
image
out=$("$P" opencl-mesa clinfo 2>&1); rc=$?
[[ $rc == 3 && $out == *"older than the mirrors"* ]] && pass "fresh prebuilt VM: opencl-mesa is a 404 before the update (exit 3)" ||
  fail "fresh prebuilt, before: rc $rc, said '$out'"
image
out=$("$FU" 2>&1); rc=$?
[[ $rc == 0 && $(tr '\n' ' ' < "$T/calls") == "omarchy-targets --hook omarchy update -y " && $out != *restart:* &&
   $(awk '$1 == "mesa"' "$T/db") == "mesa 1:26.2.4-1" ]] &&
  pass "first-update: ARM targets fixed, then omarchy update -y; same kernel: no restart" ||
  fail "first-update: rc $rc, calls '$(tr '\n' ' ' < "$T/calls")', said '$out'"
image; rm -f "$OMACVM_ARM_PACKAGE_SOURCES"; : > "$T/calls"
out=$("$FU" 2>&1); rc=$?
[[ $rc == 0 && $(tr '\n' ' ' < "$T/calls") == "omarchy update -y " && $out != *"targets not fixed"* ]] &&
  pass "first-update on an Omarchy 4.5 image: no omarchy-targets, omarchy update -y" ||
  fail "first-update, 4.5: rc $rc, calls '$(tr '\n' ' ' < "$T/calls")', said '$out'"
: > "$OMACVM_ARM_PACKAGE_SOURCES"
out=$("$P" opencl-mesa clinfo 2>&1); rc=$?
[[ $rc == 0 && $(awk '$1 == "opencl-mesa"' "$T/db") == "opencl-mesa 1:26.2.4-1" ]] &&
  pass "fresh prebuilt VM after first-update: opencl-mesa installs (the mirrors' version)" ||
  fail "after first-update: rc $rc, db '$(tr '\n' ' ' < "$T/db")', said '$out'"
image; rm -rf "$T/modules/$(uname -r)/kernel"
out=$("$FU" 2>&1); rc=$?
[[ $rc == 0 && $(tail -1 <<<"$out") == "OmacVM: restart: "* ]] &&
  pass "first-update: a new kernel: says to restart (last line)" || fail "first-update, new kernel: rc $rc, said '$out'"
image; : > "$T/update-fails"
out=$("$FU" 2>&1); rc=$?; rm -f "$T/update-fails"
[[ $rc == 1 && $(tail -1 <<<"$out") == "OmacVM: restart: "* && $out == *"omarchy update stopped"* ]] &&
  pass "first-update: the update fails: exit 1, and still says when the kernel was replaced" ||
  fail "first-update fails: rc $rc, said '$out'"
image; : > "$T/update-mesa-only"
out=$("$FU" 2>&1); rc=$?; rm -f "$T/update-mesa-only"
[[ $rc == 2 && $out == *"do not restart"* && $out != *"OmacVM: restart:"* ]] &&
  pass "first-update: graphics broken after it: exit 2, no restart" || fail "first-update, GBM broken: rc $rc, said '$out'"
mkdir -p "$T/modules/$(uname -r)/kernel"
# cmd/apply.sh's update step (its block; stand-ins for SSH and the restart).
ab=$(awk '/^if \(\( PREBUILT_FRESH \)\); then$/ {on = 1} on {print} on && /^fi$/ {exit}' src/cmd/apply.sh)
astep() {   # RC LINE...: what the block does when first-update says LINEs and exits RC
  ( FU_RC=$1; shift; FU_OUT=$(printf '%s\n' "$@"); PREBUILT_FRESH=1 IP=ip S=/s VM=vm
    gssh() { case $2 in */first-update) echo "$FU_OUT"; return "$FU_RC" ;; *) return 1 ;; esac; }
    step() { :; }; log() { echo "log $*"; }; info() { echo "info $*"; }; sleep() { :; }
    failed_part() { echo "failed $2"; }; die() { echo "die $*"; exit 1; }; vm_restart() { echo restarted; }
    set -euo pipefail; eval "$ab" ) 2>&1
}
[[ $ab == *first-update* ]] || fail "apply.sh: its update step not found"
out=$(astep 0 "OmacVM: the VM's system is up to date (GBM opens)")
[[ $out == *"log the VM's system is up to date"* && $out != *restarted* && $out != *info* ]] &&
  pass "apply: fresh prebuilt VM: updated, no restart" || fail "apply, updated: said '$out'"
out=$(astep 0 "OmacVM: the VM's system is up to date" "OmacVM: restart: the update replaced the running kernel (6.1)")
[[ $out == *"log restarting the VM"*restarted ]] && pass "apply: a new kernel: the VM restarts before the VM side" ||
  fail "apply, new kernel: said '$out'"
out=$(astep 1 "OmacVM: omarchy update stopped (exit 1)")
[[ $out == *"info the VM's system was not updated"* && $out != *die* && $out != *restarted* ]] &&
  pass "apply: not updated: goes on, says a feature may say why" || fail "apply, not updated: said '$out'"
out=$(astep 2 "OmacVM: /usr/lib/gbm/dri_gbm.so needs libLLVM.so.23.1 (not installed): do not restart the VM")
[[ $out == *"failed /usr/lib/gbm/dri_gbm.so needs libLLVM"*"die "*"do not restart"* && $out != *restarted* ]] &&
  pass "apply: graphics broken by the update: stops, no restart" || fail "apply, GBM broken: said '$out'"
out=$(astep 255)
[[ $out == *"log the connection to the VM dropped"*"info the VM's system was not updated"* && $out != *die* ]] &&
  pass "apply: the connection drops without a word: waits for the update's unit, goes on" ||
  fail "apply, connection dropped: said '$out'"
grep -q "grep -q '^OMACVM_PREBUILT_FRESH=1' <<<\"\$probe\" && { PREBUILT_FRESH=1" src/cmd/apply.sh &&
  [[ $(grep -c 'first-update' src/cmd/apply.sh) == 2 ]] &&
  pass "apply runs first-update only for a VM fresh from a prebuilt image" || fail "apply runs first-update elsewhere"
unset OMACVM_SYSTEM_UPDATE_RUN OMACVM_OMARCHY_TARGETS OMACVM_SYSTEM_UPDATE OMACVM_MODULES

# Wired in, and no other way to pacman -S in guest code.
grep -q '"$R/guest/gbm-guard" begin && GBM_GUARD=1' src/guest/install.sh &&
  grep -q '"$R/guest/gbm-guard" end' src/guest/install.sh && pass "guest/install.sh runs the GBM guard" ||
  fail "guest/install.sh does not run the GBM guard"
bad=$(git grep -nE 'pacman +(-S[a-zA-Z]*|--sync)( |$)' -- 'src/**' ':!src/tests/**' ':!src/guest/pkg-add' ':!src/vm/**' \
  ':!**/*.md' ':!src/bench/**' | grep -vE '^[^:]+:[0-9]+:\s*#' |
  grep -vE '^src/guest/omarchy-move\.sh:[0-9]+:.*pacman -Syy --noconfirm|^src/guest/omarchy-move\.sh:[0-9]+:.*cmd_pacman -S --noconfirm --ask 4 .*commit-plan|pacman -(Syu|Sy?y?uuw?|Scc|Si|Slq|Sddp) |\(pacman -S [a-z0-9 -]*\)|pacman -Q openssh [^|]*\|\| pacman -S |"\$k-headers"' || true)
# Allowed above: a full update (also -uu: the move to Omarchy 4.5 and its
# install take the snapshot's versions; omarchy-move.sh's lists again before
# one more try of the same transaction, and its download list; after a
# switch cut off once pacman wrote it, the same packages at the same
# versions again from the cache, for their hooks), cache
# cleaning and reads (-Si, -Slq, -Sddp --print); "(pacman -S x)" in a
# message; openssh only when missing; the kernel's own headers version (dkms.sh).
[[ -z $bad ]] && pass "no pacman -S/-Sy in guest code outside guest/pkg-add" || { fail "pacman -S outside guest/pkg-add:"; echo "$bad"; }
! grep -q OMACVM_SYSTEM_UPDATE_OK src/app/guest/install.sh src/guest/install.sh src/cmd/apply.sh &&
  grep -q 'vk OMACVM_SYSTEM_UPDATE_OK=1' src/cmd/graphics.sh && grep -q 'read -r -p "Update the VM' src/cmd/graphics.sh &&
  pass "only omacvm graphics updates the VM's system, after asking (or --yes)" || fail "the system update runs from apply, or unasked"
grep -q "^ExecCondition=.*OMACVM_GRAPHICS=vulkan" src/app/guest/venus/omacvm-venus-driver.service &&
  grep -q 'systemctl disable --now omacvm-venus-driver.timer' src/app/guest/venus/timer.sh &&
  pass "Venus driver unit only with Graphics Vulkan (or the vulkan feature)" || fail "Venus driver unit also runs with OpenGL"

exit $fails
