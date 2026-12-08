#!/bin/bash
# The guest's modifier keys follow each key event's flags (#412,
# omacvm-cocoa-modifier-state-logic.patch, omacvm-cocoa-modifier-state.patch):
# the patch makes ui/omacvm-modifiers.h in an empty folder and
# test-modifier-state.c runs the report's sequences, every pair and side,
# clicks after a move whose flags lag the keyboard (omacom/try-omarchy#421)
# and a random run against it, and QEMU's old rules and #412's, which must
# fail them. With ui/cocoa.m as argument (the runtime build, after the wiring
# patch): also that every input event goes through it, a pointer event as
# one that changes nothing, nothing flips a key any more, and another app in
# front lifts every key (also when another display's window had them).
#   test-modifier-state.sh                       (CI)
#   test-modifier-state.sh <patched ui/cocoa.m>  (the runtime build)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
patches=$(cd "$here/../../patches" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-modifier-state.XXXXXX")
trap 'rm -rf "$work"' EXIT
patch -s -d "$work" -p1 -f -i "$patches/omacvm-cocoa-modifier-state-logic.patch"
cc -std=c11 -Wall -Wextra -Werror -I"$work/ui" "$here/test-modifier-state.c" -o "$work/t"
"$work/t"

(( $# )) || exit 0
m=$1
fail() { echo "test-modifier-state: $m: $*" >&2; exit 1; }
body() { awk -v h="$1" '$0 == h {on=1} on {print} on && /^}$/ {exit}' "$m"; }
sync=$(body '- (void) omacvmSyncModifiers:(NSEvent *)event')
handle=$(body '- (bool) handleEventLocked:(NSEvent *)event')
init=$(body 'static void omacvm_displays_init(void)')
[[ -n $sync && -n $handle && -n $init ]] || fail "omacvmSyncModifiers, handleEventLocked or omacvm_displays_init is missing"
grep -q '#include "ui/omacvm-modifiers.h"' "$m" || fail "ui/omacvm-modifiers.h is not used"
# Nothing flips a key; no pair is released by hand outside the rules.
! grep -q 'toggleKey' "$m" || fail "a key is still flipped (toggleKey)"
! grep -qE 'if \(!\(modifiers & NSEventModifierFlag(Shift|Control|Option|Command)\)\)' <<<"$handle" ||
  fail "handleEventLocked still releases a pair by its flag"
# Every input event: after the Caps Lock check, before the injected text and the event's own handling.
awk '/qkbd_state_key_event\(kbd, KEY_CAPSLOCK, false\);/{c=NR} /\[self omacvmSyncModifiers:event\];/{s=NR; n++}
     /\[self handleInjectedText:event\]/{t=NR} /switch \(\[event type\]\) \{/{if (s && !w) w=NR}
     END{exit !(n == 1 && c && s > c && t > s && w > t)}' <<<"$handle" ||
  fail "the modifiers are not set once per event before it is handled"
# A key going down or a modifier changing may press, a key going up only release, anything else
# (the pointer, scroll, pinch) returns before the guest's keys are read; Command only while the
# VM has the keyboard.
grep -q 'OmacVMModEvent kind = type == NSEventTypeKeyUp ? OMACVM_MOD_EV_KEY_UP : OMACVM_MOD_EV_KEY;' <<<"$sync" &&
  awk '/if \(type != NSEventTypeKeyDown && type != NSEventTypeKeyUp &&$/{i=NR}
       i && NR == i + 1 && /^ *type != NSEventTypeFlagsChanged\) \{$/{c=NR} c && NR == c + 1 && /^ *return;$/{r=NR}
       /qkbd_state_key_get/ && !g {g=NR} END{exit !(r && g > r)}' <<<"$sync" ||
  fail "the event kinds are not as tested"
grep -q 'int code = type == NSEventTypeFlagsChanged ? \[event keyCode\] : -1;' <<<"$sync" ||
  fail "a flagsChanged's key code is not passed"
grep -q 'next\[p\] = omacvm_mod_next(p, now\[p\], kind, \[event modifierFlags\], code,' <<<"$sync" &&
  grep -q '!command || (captured && left_command_key_enabled),' <<<"$sync" &&
  grep -q '!command || captured);' <<<"$sync" && grep -q 'captured = \[self isKeyboardCaptured\];' <<<"$sync" ||
  fail "Command does not follow the keyboard capture (and left-command-key)"
# Option and Command swap with swap-opt-cmd, as before.
grep -q 'if (swap_opt_cmd) {' <<<"$sync" && grep -q 'keys\[OMACVM_MOD_OPTION\]\[0\] = KEY_LEFTMETA;' <<<"$sync" &&
  grep -q 'keys\[OMACVM_MOD_COMMAND\]\[0\] = KEY_LEFTALT;' <<<"$sync" || fail "swap-opt-cmd is not kept"
# Releases before presses; a key only sent when it changes.
awk '/qkbd_state_key_event\(kbd, keys\[p\]\[0\], false\);/{r=NR} /qkbd_state_key_event\(kbd, keys\[p\]\[0\], true\);/{p=NR}
     END{exit !(r && p && r < p)}' <<<"$sync" || fail "presses come before releases"
grep -q 'if (now\[p\].left && !next\[p\].left) {' <<<"$sync" && grep -q 'if (!now\[p\].left && next\[p\].left) {' <<<"$sync" ||
  fail "a key is sent without a change"
# Another app in front lifts every key: the main window's resign does it only when it was key,
# and a pointer event no longer puts a modifier right afterwards.
awk '/addObserverForName:NSApplicationDidResignActiveNotification/{o=1} o && /\[cocoaView raiseAllKeys\];/{k=1}
     o && /^    \}\];/{exit} END{exit !k}' <<<"$init" || fail "another app in front does not lift the keys"
# The flagsChanged event itself only ends there.
awk '/omacvmSyncModifiers:event/{s=1} s && /case NSEventTypeFlagsChanged:/{f=NR} f && NR > f && !/^ *(\/\*.*\*\/)?$/ {print; exit}' <<<"$handle" | grep -q 'return true;' ||
  fail "flagsChanged does more than the flags"
echo "test-modifier-state: $m: wiring ok"
