#!/bin/bash
# A mouse's Back and Forward buttons reach the VM as Back and Forward, not as
# the middle button (omacvm-cocoa-mouse-buttons*.patch, omacom/try-omarchy#497):
#   - the rules: the logic patch makes ui/omacvm-mouse-buttons.h in an empty
#     folder and test-mouse-buttons.c runs against it (buttonNumber 2, 3, 4:
#     the middle button, Back, Forward; any other none; every button the
#     windows press is let go), then the wiring from the patch's new side;
#   - with a patched ui/cocoa.m: the wiring (the main window and the other
#     displays' windows press by the event's number, the key handed back
#     first, the let-go after a drag for any button, every button let go with
#     its own sync) and the paths around it as they were (a button with the
#     place's sync, the let-go on an ungrab, a lost focus and Touch ID's
#     panel); with hw/input/virtio-input-hid.c too: the guest's tablet has
#     BTN_SIDE and BTN_EXTRA;
#   - with --self-test [<ui/cocoa.m without the patch>]: every wiring check
#     fails on that code (CI: a stub of the old code; the runtime build: the
#     real cocoa.m before the patch).
#   test-mouse-buttons.sh [<patched ui/cocoa.m> [<virtio-input-hid.c>] |
#                          --self-test [<old ui/cocoa.m>]]
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
patches=$(cd "$here/../../patches" && pwd -P)
# A function's or method's body: from its first line (exactly HEAD) to the
# first '}' at the line's start. A declaration is not it: a line ending in ';'
# before the '{' line (a method's declaration can take two lines).
body() {
  awk -v h="$2" '
    !on && $0 == h { on = 1; open = 0; buf = "" }
    on && !open { buf = buf $0 "\n"; if ($0 ~ /;$/) { on = 0; next }
                  if ($0 ~ /^\{/) { open = 1; printf "%s", buf }; next }
    on { print } on && /^}$/ { exit }' "$1"
}
# One line per check: "ok WHAT" or "FAIL WHAT".
chk() { local what=$1; shift; if "$@"; then echo "ok $what"; else echo "FAIL $what"; fi; }
has() { grep -qF -- "$2" <<<"$1"; }
# TEXT is there and has no line with A.
none() { [[ -n $1 ]] && ! grep -qF -- "$2" <<<"$1"; }
# TEXT has a line that is exactly A.
exact() { grep -qxF -- "$2" <<<"$1"; }
# In TEXT, a line with each of A, B, ... in that order (later lines each).
order() {
  local text=$1 at=0 n
  shift
  while (($#)); do
    n=$(awk -v s="$1" -v from="$at" 'NR > from && index($0, s) { print NR; exit }' <<<"$text")
    [[ -n $n ]] || return 1
    at=$n
    shift
  done
}
# What the patch adds: each fails on the code before it.
checks() {
  local m=$1 all mdown mup raise hdown hup
  all=$(cat "$m")
  mdown=$(body "$m" '- (void) otherMouseDown:(NSEvent *)event')
  mup=$(body "$m" '- (void) otherMouseUp:(NSEvent *)event')
  raise=$(body "$m" '- (void) raiseAllButtons')
  hdown=$(body "$m" '- (void)otherMouseDown:(NSEvent *)e')
  hup=$(body "$m" '- (void)otherMouseUp:(NSEvent *)e')
  chk "the rules are included" has "$all" '#include "ui/omacvm-mouse-buttons.h"'
  chk "the main window: a button going down by the event's number" \
    has "$mdown" 'int button = omacvm_other_button([event buttonNumber]);'
  chk "... a button QEMU names goes down, any other gives only the place" order "$mdown" \
    'if (button >= 0) {' '[self handleMouseEvent:event button:button down:true];' \
    '} else {' '[self handleMouseEvent:event];'
  chk "the main window: a button going up by the event's number" \
    has "$mup" 'int button = omacvm_other_button([event buttonNumber]);'
  chk "... the same way, then the let-go after a drag for any button" order "$mup" \
    'if (button >= 0) {' '[self handleMouseEvent:event button:button down:false];' \
    '} else {' '[self handleMouseEvent:event];' '[self omacvmUngrabAfterDrag];'
  chk "another display's window: the key back first, then the button by the event's number" order "$hdown" \
    '[self handKeyBack];' '[self send:e button:omacvm_other_button([e buttonNumber]) down:true];'
  chk "... and up the same way, then the let-go after a drag" order "$hup" \
    '[self send:e button:omacvm_other_button([e buttonNumber]) down:false];' '[cocoaView omacvmUngrabAfterDrag];'
  chk "the let-go releases every button the windows press, with its own sync" order "$raise" \
    'for (size_t i = 0; i < ARRAY_SIZE(omacvm_mouse_buttons); i++) {' \
    'qemu_input_queue_btn(dcl.con, omacvm_mouse_buttons[i], false);' 'qemu_input_event_sync();'
  chk "the middle button only through the rules (no window names it)" none "$all" 'INPUT_BUTTON_MIDDLE'
}
# What must stay as it was (passes before and after the patch).
same() {
  local m=$1 hid=${2:-} btn place head ungrab letgo touchid mup tablet
  btn=$(body "$m" '- (void) handleMouseEvent:(NSEvent *)event button:(InputButton)button down:(bool)down')
  place=$(body "$m" '- (void) handleMouseEvent:(NSEvent *)event')
  head=$(body "$m" '- (void) omacvmHeadEvent:(NSEvent *)event view:(NSView *)view output:(int)output')
  ungrab=$(body "$m" '- (void) ungrabMouse')
  letgo=$(body "$m" 'static void omacvm_key_let_go(void)')
  touchid=$(body "$m" 'static void omacvm_touchid_will_show(void)')
  mup=$(body "$m" '- (void) otherMouseUp:(NSEvent *)event')
  chk "the main window: a button goes with the place's sync" order "$btn" \
    'qemu_input_queue_btn(dcl.con, button, down);' '[self handleMouseEvent:event];'
  chk "... which syncs" has "$place" 'qemu_input_event_sync();'
  chk "another display's window: a button only when it is one (-1: a move), then the sync" order "$head" \
    'if (button >= 0) {' 'qemu_input_queue_btn(dcl.con, button, down);' 'qemu_input_event_sync();'
  chk "the main window: the let-go after a drag is outside the button's branches" \
    exact "$mup" '    [self omacvmUngrabAfterDrag];'
  chk "letting go of the pointer lets go of the buttons" has "$ungrab" '[self raiseAllButtons];'
  chk "a lost focus lets go of the pointer" has "$letgo" '[cocoaView ungrabMouse];'
  chk "Touch ID's panel lets go of the pointer" has "$touchid" '[cocoaView ungrabMouse];'
  if [[ -n $hid ]]; then
    tablet=$(body "$hid" 'static void virtio_tablet_init(Object *obj)')
    chk "the guest's pointer has Back: BTN_SIDE" grep -qE '^ *\[INPUT_BUTTON_SIDE\] *= BTN_SIDE,$' "$hid"
    chk "... and Forward: BTN_EXTRA" grep -qE '^ *\[INPUT_BUTTON_EXTRA\] *= BTN_EXTRA,$' "$hid"
    chk "... on the tablet the VM uses" has "$tablet" 'virtio_input_extend_config(vinput, keymap_button,'
  fi
}
if [[ ${1:-} == --self-test ]]; then
  old=${2:-}
  if [[ -z $old ]]; then
    T=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-mouse-buttons.XXXXXX")
    trap 'rm -rf "$T"' EXIT
    # The code before the patch: every button past the right one the middle one.
    { printf -- '- (void) otherMouseDown:(NSEvent *)event\n{\n'
      printf '    [self handleMouseEvent:event button:INPUT_BUTTON_MIDDLE down:true];\n}\n'
      printf -- '- (void) otherMouseUp:(NSEvent *)event\n{\n'
      printf '    [self handleMouseEvent:event button:INPUT_BUTTON_MIDDLE down:false];\n'
      printf '    [self omacvmUngrabAfterDrag];\n}\n'
      printf -- '- (void) raiseAllButtons\n{\n    with_bql(^{\n'
      printf '        qemu_input_queue_btn(dcl.con, INPUT_BUTTON_LEFT, false);\n'
      printf '        qemu_input_queue_btn(dcl.con, INPUT_BUTTON_RIGHT, false);\n'
      printf '        qemu_input_queue_btn(dcl.con, INPUT_BUTTON_MIDDLE, false);\n    });\n}\n'
      printf -- '- (void)otherMouseDown:(NSEvent *)e\n{\n    [self handKeyBack];\n'
      printf '    [self send:e button:INPUT_BUTTON_MIDDLE down:true];\n}\n'
      printf -- '- (void)otherMouseUp:(NSEvent *)e\n{\n'
      printf '    [self send:e button:INPUT_BUTTON_MIDDLE down:false];\n'
      printf '    [cocoaView omacvmUngrabAfterDrag];\n}\n'; } > "$T/old.m"
    old=$T/old.m
  fi
  passed=$(checks "$old" | grep '^ok ')
  if [[ -z $passed ]]; then echo "ok   every wiring check fails on the code without the patch ($old)"; exit 0; fi
  echo "FAIL these wiring checks pass on the code without the patch ($old):" >&2
  echo "$passed" >&2
  exit 1
fi
if [[ $# -ge 1 ]]; then
  out=$( { checks "$1"; same "$1" "${2:-}"; } | grep '^FAIL ')
  if [[ -n $out ]]; then echo "test-mouse-buttons: $1:" >&2; echo "$out" >&2; exit 1; fi
  echo "test-mouse-buttons: $1: wiring ok"
  exit 0
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/omacvm-mouse-buttons.XXXXXX")
trap 'rm -rf "$work"' EXIT
patch -s -d "$work" -p1 -f -i "$patches/omacvm-cocoa-mouse-buttons-logic.patch" || exit 1
san=("-fsanitize=address,undefined")
cc -std=c11 -Wall -Wextra -Werror "${san[@]}" -x c /dev/null -c -o "$work/probe.o" 2>/dev/null || san=()
cc -std=c11 -Wall -Wextra -Werror ${san[@]+"${san[@]}"} -I"$work/ui" "$here/test-mouse-buttons.c" \
  -o "$work/test-mouse-buttons" || exit 1
"$work/test-mouse-buttons" || exit 1
# The wiring from the patch's new side: context and added lines, without the removed ones.
awk '/^@@/ {on=1; next} on && /^-/ {next} on {print substr($0, 2)}' \
  "$patches/omacvm-cocoa-mouse-buttons.patch" > "$work/new.m"
out=$(checks "$work/new.m" | grep '^FAIL ')
if [[ -n $out ]]; then echo "test-mouse-buttons: the patch's wiring:" >&2; echo "$out" >&2; exit 1; fi
echo "test-mouse-buttons: the patch's wiring ok"
