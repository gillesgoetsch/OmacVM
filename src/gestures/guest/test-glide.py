#!/usr/bin/env python3
"""Offline test of scroll momentum's two-finger touches (src/gestures/mac/test.sh):
made-up trackpad lines through the guest daemon's handle(), its virtual touchpad
recorded, a made-up clock. No VM, no uinput.
  - a quick flick for which macOS also reports a pinch ("P") scrolls as one without;
  - a pinch goes to the raw fingers, as a new touch, also after scrolling, and
    libinput sees it at once: small and slow ones, one finger resting;
  - fingers that drift apart over a long scroll stay a scroll;
  - after the lift the page soon moves as fast as macOS scrolls, and as far.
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
SIZE = [15600, 9600]           # the trackpad, 1/100 mm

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


def play(steps, natural=True, momentum=(), rest=200):
    """The fingers' positions (mm; x, y down) and macOS's lines, one step each
    STEP, then the lift, macOS's momentum and `rest` steps without any. Returns
    (touch, glide): the frames on the virtual touchpad while the fingers touch,
    and after."""
    pad = Pad()
    glide = g.Glide(pad)
    say = lambda line: g.handle(line.encode().split(), pad, None, glide)
    with contextlib.redirect_stdout(io.StringIO()):
        say(f"O {int(natural)} {SIZE[0]} {SIZE[1]}")
    for step in steps:
        if step == PINCH:
            say("P")
            continue
        (ax, ay), (bx, by), scroll = step
        if scroll:
            say(f"A 0 {scroll:.2f}")
        w, h = SIZE[0] / 100, SIZE[1] / 100
        say(f"F 2 1 {ax / w:.5f} {ay / h:.5f} 0.5 2 {bx / w:.5f} {by / h:.5f} 0.5")
        now[0] += STEP
    touch, pad.frames = pad.frames, []
    say("F 0")
    now[0] += STEP
    for dy in [*momentum, *[0] * rest]:
        if dy:
            say(f"W 0 {dy:.2f}")
        for _ in range(3):         # the daemon looks every 2 to 3 ms
            now[0] += STEP / 3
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


def libinput_sees(steps):
    """libinput's rule for a pinch, on the first two frames of the raw touch: each finger 1.5 mm or
    more, away from the other's way (one that stays within 1.5 mm while the other goes 4 mm is a
    resting thumb there, and no pinch)."""
    frames = play(steps)[0]
    if [] not in frames:
        return "no new touch"
    first, then = frames[frames.index([]) + 1:][:2]
    (ax, ay), (bx, by) = [((q[0] - p[0]) / g.RES, (q[1] - p[1]) / g.RES) for p, q in zip(first, then)]
    if min(math.hypot(ax, ay), math.hypot(bx, by)) < 1.5:
        return f"moved {math.hypot(ax, ay):.1f} and {math.hypot(bx, by):.1f} mm"
    return "a pinch" if ax * bx + ay * by < 0 else "the same way"


# What the fingers did before the switch counts for libinput: else a pinch needs 3 mm more, a small
# one (6 to 9 mm) none at all, and one with a resting finger never came.
for what, steps in (("a small one, 7 mm", spread(30, 37)), ("a small one together, 7 mm", spread(40, 33)),
                    ("a slow one, 5 mm/s", spread(30, 40, 5)), ("one finger rests", one),
                    ("scrolled 40 mm before", up + apart)):
    got = libinput_sees(steps[:3] + [PINCH] + steps[3:])
    expect(f"{what}: libinput has its pinch with the second frame", got == "a pinch", got)

# Another trackpad (the "O" line): the rule is in millimetres of the finger, not in parts of the pad.
for w, h in ((12400, 7600), (16000, 11490)):
    for what, steps, want in (("5 mm of spread", spread(30, 35), "no new touch"), ("7 mm", spread(30, 37), "a pinch")):
        SIZE[:] = w, h
        got = libinput_sees(steps[:3] + [PINCH] + steps[3:])
        SIZE[:] = 15600, 9600
        expect(f"a {w / 100:.0f} x {h / 100:.0f} mm trackpad, {what}: {'a scroll still' if want != 'a pinch' else want}", got == want, got)
real, seen = raw_after(apart)
expect("fingers apart, no pinch from macOS: spacing kept", set(seen) == {25.0}, seen)

# Fingers never keep their spacing exactly: over a long scroll they drift apart
# further than a pinch needs at once.
seen = gaps(play(flick(True, pinch_at=4, drift=9.0, length=75.0))[0])
expect("a long flick, the fingers 9 mm further apart at its end: a scroll", set(seen) == {24.0}, seen)

# The glide smooths macOS's momentum: that must not hold the page back at the lift.
momentum = [-7 * 300 * STEP * math.exp(-i * STEP / 0.325) for i in range(200)]


def share(momentum, rest):
    """How far the page came, of macOS's way."""
    touch, glide = play(flick(True), True, momentum, rest)
    return travel(touch[-1:] + glide) * g.RES / g.POINT_UNITS / sum(momentum)


early, whole = share(momentum[:5], 0), share(momentum, 200)
expect("the page comes 70 % of macOS's way in the momentum's first 40 ms", early > 0.7, f"{early:.0%}")
expect("... and as far as macOS in the end", 0.95 < whole < 1.05, f"{whole:.0%}")

sys.exit(1 if fails else 0)
