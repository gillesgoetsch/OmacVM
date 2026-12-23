#!/usr/bin/env python3
"""Offline test of scroll momentum's two-finger touches (src/gestures/mac/test.sh):
made-up trackpad lines through the guest daemon's handle(), its virtual touchpad
recorded, a made-up clock. No VM, no uinput.
  - a quick flick for which macOS also reports a pinch ("P") scrolls as one without;
  - a pinch goes to the raw fingers, as a new touch, also after scrolling;
  - fingers that drift apart over a long scroll stay a scroll.
"""
import contextlib
import importlib.machinery
import importlib.util
import io
import math
import os
import sys
import types


class _Codes:
    def __getattr__(self, name):
        return 0


evdev = types.ModuleType("evdev")
evdev.AbsInfo = object
evdev.UInput = object
evdev.ecodes = _Codes()
sys.modules["evdev"] = evdev
os.environ["OMACVM_FEATURE_scroll_momentum"] = "on"
DAEMON = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "omacvm-gestures")
loader = importlib.machinery.SourceFileLoader("omacvm_gestures_daemon", DAEMON)
spec = importlib.util.spec_from_loader(loader.name, loader)
g = importlib.util.module_from_spec(spec)
loader.exec_module(g)

now = [0.0]
g.time = types.SimpleNamespace(monotonic=lambda: now[0], time=lambda: now[0],
                               sleep=lambda s: now.__setitem__(0, now[0] + s))
g.load_cal = lambda: 1.0       # not this machine's own calibration
g.Glide.calibrate = lambda self: None
STEP = 0.008                   # s between the trackpad's frames
PINCH = "pinch"

fails = 0


def expect(what, ok, got=""):
    global fails
    print(("ok   " if ok else "FAIL ") + what + ("" if ok else f" (got {got})"))
    fails += not ok


class Pad:
    """The virtual touchpad: every frame written to it."""

    def __init__(self):
        self.frames = []

    def frame(self, contacts):
        self.frames.append([(c[1], c[2]) for c in contacts])


def play(steps, natural=True, momentum=()):
    """The fingers' positions (mm; x, y down) and macOS's lines, one step each
    STEP, then the lift and macOS's momentum. Returns (touch, glide): the frames
    on the virtual touchpad while the fingers touch, and after."""
    pad = Pad()
    glide = g.Glide(pad)
    say = lambda line: g.handle(line.encode().split(), pad, None, glide)
    with contextlib.redirect_stdout(io.StringIO()):
        say(f"O {int(natural)} 15600 9600")
    for step in steps:
        if step == PINCH:
            say("P")
            continue
        (ax, ay), (bx, by), scroll = step
        if scroll:
            say(f"A 0 {scroll:.2f}")
        say(f"F 2 1 {ax / 156:.5f} {ay / 96:.5f} 0.5 2 {bx / 156:.5f} {by / 96:.5f} 0.5")
        now[0] += STEP
    touch, pad.frames = pad.frames, []
    say("F 0")
    for dy in momentum:
        now[0] += STEP
        say(f"W 0 {dy:.2f}")
        glide.idle()
    for _ in range(200):
        now[0] += STEP
        glide.idle()
    return touch, pad.frames


def travel(frames):
    """How far down the two fingers' centre went, mm, within each touch (a lift between two does not count)."""
    total, last = 0.0, None
    for f in frames:
        y = sum(p[1] for p in f) / 2 if len(f) == 2 else None
        if y is not None and last is not None:
            total += y - last
        last = y
    return total / g.RES


def gaps(frames):
    """The two fingers' spacing in each frame, mm; None for a lift."""
    return [math.dist(*f) / g.RES if len(f) == 2 else None for f in frames]


def flick(natural, pinch_at=None, drift=3.0, length=30.0, speed=300.0):
    """Two fingers up the trackpad, drifting apart on the way; macOS scrolls 7 points per mm."""
    n = round(length / speed / STEP)
    way = 1 if natural else -1
    steps = []
    for i in range(n + 1):
        y, d = 80 - length * i / n, drift * i / n / 2
        if i == pinch_at:
            steps.append(PINCH)
        steps.append(((66 - d, y), (90 + d, y), -way * 7 * length / n if i else 0))
    return steps


for natural in (False, True):
    kind = "natural" if natural else "traditional"
    way = -1 if natural else 1       # the virtual fingers' direction for fingers going up
    momentum = [way * 12.0] * 20
    plain, glide = play(flick(natural), natural, momentum)
    pinch, pglide = play(flick(natural, pinch_at=4), natural, momentum)
    expect(f"{kind} scrolling: a flick scrolls the Mac's way", travel(plain) * way > 0, f"{travel(plain):.1f} mm")
    expect(f"{kind} scrolling: a flick macOS also calls a pinch scrolls the same",
           pinch == plain and pglide == glide, f"{travel(pinch):.1f} mm, without the pinch {travel(plain):.1f} mm")


def spread(start, end, speed=60.0, y=48.0):
    """The fingers' spacing from start to end mm, the centre still."""
    n = round(abs(end - start) / speed / STEP)
    out = []
    for i in range(n + 1):
        d = (start + (end - start) * i / n) / 2
        out.append(((78 - d, y), (78 + d, y), 0))
    return out


def raw_after(steps):
    """The fingers' own spacing at the end (steps ends with a frame), and the virtual fingers' in each frame."""
    return math.dist(*steps[-1][:2]), gaps(play(steps)[0])


def is_pinch(real, seen, start, by):
    """The virtual fingers lift, and are the real ones from at most `by` mm of spread on."""
    if None not in seen:
        return False
    own = seen[seen.index(None) + 1:]
    return None not in own and abs(own[0] - start) < by and abs(own[-1] - real) < 0.1


for what, start, end in (("apart", 25, 65), ("together", 65, 25)):
    s = spread(start, end)
    for when, at, by in (("early", 3, 6), ("late", len(s) // 3, 14)):
        real, seen = raw_after(s[:at] + [PINCH] + s[at:])
        expect(f"fingers {what}, macOS's pinch {when}: a pinch within {by} mm", is_pinch(real, seen, start, by), seen)
apart = spread(25, 65)
# 40 mm of scrolling first, then a pinch in the same touch
up = [((65.5, 88 - i), (90.5, 88 - i), 7) for i in range(41)]
real, seen = raw_after(up + apart[:6] + [PINCH] + apart[6:])
expect("scrolled 40 mm, then a pinch: a pinch", is_pinch(real, seen, 25, 6), seen)
# one finger rests, the other moves away; also with a little scrolling the same way before
one = [((60, 48), (80 + i, 48), 0) for i in range(41)]
real, seen = raw_after(one[:4] + [PINCH] + one[4:])
expect("one finger rests, one moves: a pinch", is_pinch(real, seen, 20, 7), seen)
real, seen = raw_after([((58, 48), (78, 48), 0), ((59, 48), (79, 48), 7)] + one[:3] + [PINCH] + one[3:])
expect("... scrolled 2 mm before: a pinch", is_pinch(real, seen, 20, 9), seen)
real, seen = raw_after(apart)
expect("fingers apart, no pinch from macOS: spacing kept", set(seen) == {25.0}, seen)

# Fingers never keep their spacing exactly: over a long scroll they drift apart
# further than a pinch needs at once.
seen = gaps(play(flick(True, pinch_at=4, drift=9.0, length=75.0))[0])
expect("a long flick, the fingers 9 mm further apart at its end: a scroll", set(seen) == {24.0}, seen)

sys.exit(1 if fails else 0)
