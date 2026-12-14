#!/bin/bash
# Every held key goes up when the screen locks, the displays sleep or another
# user's session comes up (omacvm-cocoa-keys-lock-let-go.patch): the guest's
# modifiers follow key events only (omacvm-cocoa-modifier-state.patch, #888),
# so a pointer event no longer lets go of one whose key-up went to the lock
# screen (Control-Command-Q).
#   test-keys-lock.sh                          CI: the patch's new side has the
#                                              let-go, its old side not
#   test-keys-lock.sh <patched ui/cocoa.m>     the runtime build, after the patch
#   test-keys-lock.sh --self-test <ui/cocoa.m> the same check fails on the code
#                                              before the patch
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
patch_file=$here/../../patches/omacvm-cocoa-keys-lock-let-go.patch
# A function's or method's body: from the line that is exactly HEAD to the first '}' at a line's start.
body() { awk -v h="$2" '$0 == h {on=1} on {print} on && /^}$/ {exit}' "$1"; }
# TEXT lifts the keys at the step into locked: the let-go before the lock state changes.
lifts() {
  awk '/^ *if \(locked && !omacvm_ds_timer\.locked\) \{$/ {i = NR}
       i && NR == i + 1 && /^ *\[cocoaView raiseAllKeys\];$/ {r = NR}
       /omacvm_ds_lock\(&omacvm_ds_timer, locked,/ || /omacvm_ds_locked_at = omacvm_ds_clock\(\);/ {if (!l) l = NR}
       END {exit !(r && (l == 0 || l > r))}' <<<"$1"
}
# A patched ui/cocoa.m: the lock change lifts the keys, and the lock watch's notices reach it.
wired() {
  local m=$1 f n
  f=$(body "$m" 'static void omacvm_ds_lock_changed(const char *why)')
  [[ -n $f ]] || { echo "test-keys-lock: $m has no omacvm_ds_lock_changed" >&2; return 2; }
  lifts "$f" || { echo "test-keys-lock: $m: locking does not lift the held keys" >&2; return 1; }
  for n in locked asleep away testLocked; do
    body "$m" "- (void)$n:(NSNotification *)n" | grep -q 'omacvm_ds_lock_changed(' ||
      { echo "test-keys-lock: $m: the lock watch's $n: does not reach the lock change" >&2; return 1; }
  done
  body "$m" '- (void) raiseAllKeys' | grep -q 'qkbd_state_lift_all_keys(kbd);' ||
    { echo "test-keys-lock: $m: raiseAllKeys does not lift the keys" >&2; return 1; }
}
case ${1:-} in
  --self-test)
    [[ -s ${2:-} ]] || { echo "usage: test-keys-lock.sh --self-test <ui/cocoa.m before the patch>" >&2; exit 2; }
    [[ -n $(body "$2" 'static void omacvm_ds_lock_changed(const char *why)') ]] ||
      { echo "test-keys-lock: $2 has no omacvm_ds_lock_changed" >&2; exit 1; }
    if wired "$2" 2>/dev/null; then echo "test-keys-lock: FAIL the check passes on $2 without the patch" >&2; exit 1; fi
    echo "test-keys-lock: ok, the check fails on the code before the patch"
    ;;
  "")
    # The patch's sides: - the code before, + after.
    old=$(awk '/^@@/ {on=1; next} on && !/^\+/ {print substr($0, 2)}' "$patch_file")
    new=$(awk '/^@@/ {on=1; next} on && !/^-/ {print substr($0, 2)}' "$patch_file")
    [[ -n $old && -n $new ]] || { echo "test-keys-lock: no hunk in $patch_file" >&2; exit 1; }
    lifts "$new" || { echo "test-keys-lock: the patch does not lift the keys at the lock" >&2; exit 1; }
    ! lifts "$old" || { echo "test-keys-lock: the check passes on the patch's old side" >&2; exit 1; }
    echo "test-keys-lock: the patch's let-go ok (and missing before it)"
    ;;
  *)
    wired "$1" || exit 1
    echo "test-keys-lock: $1: the held keys go up at the lock"
    ;;
esac
