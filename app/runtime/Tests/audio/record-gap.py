#!/usr/bin/env python3
"""record-gap.py [RECORDINGS]: does a recording stop the VM's playback?

In the guest, with alsa-utils and nothing else using the sound card: plays
silence, records two seconds at a time, and prints for each recording the
longest time the card took no playback data and how long the recording began
with digital silence. A gap that comes with "late" is the VM (or this script)
not running, not the sound.
"""
import array
import re
import subprocess
import sys
import threading
import time

CARD = ["-q", "-D", "hw:0,0", "-t", "raw", "-f", "S16_LE", "-r", "48000", "-c", "2"]
STATUS = "/proc/asound/card0/pcm0p/sub0/status"

moves, wakes = [], []


def watch():
    last, prev = None, time.monotonic()
    while True:
        now = time.monotonic()
        wakes.append((now, now - prev))
        prev = now
        with open(STATUS) as f:
            pos = re.search(r"hw_ptr\s*:\s*(\d+)", f.read())
        if pos and pos[1] != last:
            last = pos[1]
            moves.append(now)
        time.sleep(0.001)


# -M: a write to a card that stands still would fail after about 0.1 s.
play = subprocess.Popen(["aplay", "-M", *CARD, "/dev/zero"])
time.sleep(2)
threading.Thread(target=watch, daemon=True).start()
time.sleep(1)
try:
    for n in range(int(sys.argv[1]) if len(sys.argv) > 1 else 10):
        begin = time.monotonic()
        sound = subprocess.run(["arecord", *CARD, "-d", "2"], stdout=subprocess.PIPE, check=True).stdout
        end = time.monotonic()
        moved = [t for t in moves if begin <= t <= end]
        gap = max((b - a for a, b in zip([begin, *moved], [*moved, end])), default=0)
        late = max(d for t, d in wakes if begin <= t <= end)
        first = next((i for i, v in enumerate(array.array("h", sound)) if v), None)
        silent = "all" if first is None else f"{first / 96:.0f} ms"
        print(f"recording {n + 1}: playback gap {gap * 1000:.0f} ms (late {late * 1000:.0f} ms), silent start {silent}")
        time.sleep(1)
finally:
    play.terminate()
