#!/usr/bin/env python3
"""A real QEMU records from a made-up microphone (qemu-mac-mic.patch).

No guest system: the machine's one CPU runs 27 instructions that do register
accesses for this script (STUB), and the script is the sound driver: it sets
QEMU's intel-hda up, starts and stops the capture stream, and reads what was
recorded from the VM's memory. The microphone is slow-capture-start.c, which
QEMU must have loaded before anything records: never a real one, no
permission, no sound (SDL's playback driver is the dummy).

In order: a start and its sound; QMP stop and cont, and the guest's own stop
(the microphone must stop each time: macOS's privacy indicator); another
default input while recording; a microphone that is gone, and one whose IO
stops; a start that fails, the guest's other stream format, and a start that
works (qemu.log must say so: omacvm check reads its last word); a microphone
that goes on refusing to start, which is tried less and less often, while
another input, a new recording and the loss of the old one wait for nothing.
Then, with
in.fixed-settings=off, where each new stream format ends QEMU's voice and
makes another (in the app's VMs a voice lasts as long as QEMU): voices that end
in the middle of a microphone's start; no microphone may be left running.
"""
import argparse
import mmap
import os
import re
import signal
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "net"))
import importlib  # noqa: E402
Qmp = importlib.import_module("slirp-udp-stall").Qmp

# mov x9, #0xf4; msr cntkctl_el1, x9      a wfe wakes about every ms
# mov x1, #0x40201000; mov w6, #0         the mailbox; the last request done
# 1: ldr w2, [x1]; cmp w2, w6; b.ne 2f; wfe; b 1b
# 2: dmb sy; ldr w3, [x1, #4]; ldr x4, [x1, #8]; ldr w5, [x1, #16]
#    cbz w3, 4f; cmp w3, #2; b.eq 3f; str w5, [x4]; b 5f
# 3: strh w5, [x4]; b 5f
# 4: ldr w5, [x4]; str w5, [x1, #20]
# 5: dsb sy; str w2, [x1, #24]; mov w6, w2; b 1b
STUB = struct.pack("<27I",
    0xd2801e89, 0xd518e109, 0xd2a80401, 0xf2820001, 0x52800006, 0xb9400022, 0x6b06005f, 0x54000061, 0xd503205f,
    0x17fffffc, 0xd5033fbf, 0xb9400423, 0xf9400424, 0xb9401025, 0x340000e3, 0x7100087f, 0x54000060, 0xb9000085,
    0x14000005, 0x79000085, 0x14000003, 0xb9400085, 0xb9001425, 0xd5033f9f, 0xb9001822, 0x2a0203e6, 0x17ffffeb)
# QEMU puts its device tree into the first megabyte
RAM, CODE, MAILBOX, BDL = 0x40000000, 0x40200000, 0x40201000, 0x40202000
SOUND, SOUND_LEN = 0x40210000, 0x10000
ECAM, BAR = 0x3f000000, 0x10000000
ADC, TAG = 4, 1                       # hda-micro's input, our stream's number
F48000, F44100 = 0x0011, 0x4011       # 16 bits, stereo
READ, WRITE, WRITE16 = 0, 1, 2


class Failed(Exception):
    pass


class Machine:
    def __init__(self, qemu, dylib, work, start_ms, voices):
        self.work, self.seq = work, 0
        self.state("1")
        stub, ram = os.path.join(work, "stub.bin"), os.path.join(work, "ram")
        with open(stub, "wb") as f:
            f.write(STUB)
        with open(ram, "wb") as f:
            f.truncate(16 << 20)
        self.log = os.path.join(work, "qemu.log")
        env = {k: v for k, v in os.environ.items() if not k.startswith(("OMACVM_", "OMARCHY_SDL_"))}
        env.update(DYLD_INSERT_LIBRARIES=dylib, SLOWMIC_STATE=os.path.join(work, "state"),
                   SLOWMIC_MS=str(start_ms), SDL_AUDIODRIVER="dummy", SDL_AUDIO_DRIVER="dummy", OMACVM_LOGS=work)
        self.proc = subprocess.Popen(
            [qemu, "-nodefaults", "-display", "none", "-machine", "virt,highmem=off,memory-backend=ram", "-accel", "hvf",
             "-cpu", "host", "-m", "16M", "-object", "memory-backend-file,id=ram,size=16M,share=on,mem-path=" + ram,
             "-device", "loader,file=%s,addr=0x%x,force-raw=on,cpu-num=0" % (stub, CODE),
             "-audiodev", "sdl,id=snd0,timer-period=1000" + voices, "-device", "intel-hda,id=hda0,addr=1,romfile=",
             "-device", "hda-micro,bus=hda0.0,audiodev=snd0",
             "-qmp", "unix:%s,server=on,wait=off" % os.path.join(work, "qmp")],
            stdin=subprocess.DEVNULL, stdout=open(self.log, "ab"), stderr=subprocess.STDOUT, env=env)
        self.qmp = Qmp(os.path.join(work, "qmp"), 20)
        with open(ram, "r+b") as f:
            self.ram = mmap.mmap(f.fileno(), 0)
        if "slowmic: loaded" not in self.logged():
            raise Failed("the made-up microphone is not loaded: nothing may record")

    def close(self):
        self.proc.send_signal(signal.SIGTERM)
        try:
            return self.proc.wait(10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            return "no end in 10 s"

    def state(self, what):
        path = os.path.join(self.work, "state")
        with open(path + ".new", "w") as f:
            f.write(what)
        os.rename(path + ".new", path)      # never seen empty

    def logged(self):
        with open(self.log, errors="replace") as f:
            return f.read()

    def access(self, op, addr, value=0):
        self.seq += 1
        box = MAILBOX - RAM
        struct.pack_into("<IQI", self.ram, box + 4, op, addr, value)
        struct.pack_into("<I", self.ram, box, self.seq)
        deadline = time.monotonic() + 5
        while struct.unpack_from("<I", self.ram, box + 24)[0] != self.seq:
            if self.proc.poll() is not None:
                raise Failed("QEMU ended with %s" % self.proc.returncode)
            if time.monotonic() > deadline:
                raise Failed("the VM did not do an access to 0x%x" % addr)
            time.sleep(0.0005)
        return struct.unpack_from("<I", self.ram, box + 20)[0]

    def codec(self, verb):
        self.access(WRITE16, BAR + 0x68, 2)             # IRS: the last answer is read
        self.access(WRITE, BAR + 0x60, ADC << 20 | verb)
        self.access(WRITE16, BAR + 0x68, 1)
        if not self.access(READ, BAR + 0x68) & 2:
            raise Failed("the codec did not answer verb 0x%x" % verb)

    def boot(self):
        conf = ECAM + (1 << 15)
        self.access(WRITE, conf + 0x10, BAR)
        self.access(WRITE, conf + 4, 6)
        self.access(WRITE, BAR + 8, 1)                  # out of reset
        for i in range(2):
            struct.pack_into("<QII", self.ram, BDL - RAM + 16 * i, SOUND + i * SOUND_LEN // 2, SOUND_LEN // 2, 0)
        self.access(WRITE, BAR + 0x98, BDL)
        self.access(WRITE, BAR + 0x88, SOUND_LEN)
        self.access(WRITE16, BAR + 0x8c, 1)
        self.format(F48000)
        self.codec(0x706 << 8 | TAG << 4)

    def format(self, fmt):
        self.access(WRITE16, BAR + 0x92, fmt)
        self.codec(0x2 << 16 | fmt)

    def record(self, on):
        self.access(WRITE, BAR + 0x80, TAG << 20 | (2 if on else 0))

    def loudest(self, seconds=0.12):
        """The loudest sample of what is recorded in the next SECONDS; None: nothing was."""
        self.ram[SOUND - RAM:SOUND - RAM + SOUND_LEN] = b"\x01\x80" * (SOUND_LEN // 2)
        time.sleep(seconds)
        got = [abs(s) for s in struct.unpack("<%dh" % (SOUND_LEN // 2), self.ram[SOUND - RAM:SOUND - RAM + SOUND_LEN])
               if s != -32767]
        return max(got) if got else None

    def hears(self, low, high, seconds, what):
        deadline = time.monotonic() + seconds
        while True:
            peak = self.loudest()
            if peak is not None and low <= peak <= high:
                return
            if time.monotonic() > deadline:
                raise Failed("%s: the loudest sample is %s, not %d to %d" % (what, peak, low, high))

    def silent(self, seconds, what):
        self.hears(0, 0, seconds, what)

    def tone(self, seconds, what):
        self.hears(10000, 13000, seconds, what)         # 0.35 of 32768

    def count(self, text):
        return self.logged().count(text)

    def until(self, text, count, seconds, what):
        deadline = time.monotonic() + seconds
        while self.count(text) < count:
            if time.monotonic() > deadline:
                raise Failed("%s: %d times %r in qemu.log, not %d" % (what, self.count(text), text, count))
            time.sleep(0.02)

    def last_word(self):
        """What omacvm check's microphone line goes by (src/cmd/check.sh)."""
        words = re.findall("the Mac's microphone (did not start|works again)", self.logged())
        return words[-1] if words else None


STARTS, STOPPED = "slowmic: microphone 1 starts", "fake mic: microphone 1 stopped"
STOPPED2, GONE = "fake mic: microphone 2 stopped", "the Mac's microphone is gone or stopped"


def run(m):
    m.boot()
    if m.count("starts"):
        raise Failed("a microphone started before the guest records")
    m.record(True)
    m.silent(0.3, "until the microphone runs")          # its start takes 0.5 s
    m.tone(2, "a recording")
    print("ok: a recording: silence until the microphone runs, then its sound")

    m.qmp.call("stop")
    m.until(STOPPED, 1, 1, "the VM is paused")
    m.qmp.call("cont")
    m.tone(2, "the VM goes on")
    m.record(False)
    m.until(STOPPED, 2, 1, "the guest stops its recording")
    time.sleep(1.2)
    if m.count(STARTS) != 2:
        raise Failed("a microphone started with nobody recording")
    print("ok: the VM paused, and the guest's own stop: the microphone stops, and only then starts again")

    m.record(True)
    m.tone(2, "recording again")
    m.state("2")
    m.hears(20000, 26000, 2, "another default input")   # 0.75 of 32768
    m.until(STOPPED, 3, 1, "the input before it")
    m.state("1")
    m.tone(2, "the first input again")
    print("ok: another default input while recording: its sound, and the one before it stops")

    m.state("0")
    m.silent(2, "the microphone is gone")
    m.state("1")
    m.tone(4, "the microphone is back")
    before = m.count(STARTS)
    m.state("s")
    m.silent(2, "the microphone's IO stopped")
    m.until(STARTS, before + 1, 4, "the microphone's IO stopped")
    time.sleep(1)                   # this start gives no sound: QEMU's next one comes after 5 s
    m.state("1")
    m.tone(9, "the microphone's IO again")
    if m.count(GONE) != 2:          # the start under "s" gave no sound: not said again
        raise Failed("qemu.log says %d times that the microphone is gone or stopped, not 2" % m.count(GONE))
    print("ok: a microphone that is gone, and one that stops: silence, then its sound again")

    m.record(False)
    m.state("f")
    m.record(True)
    m.until("the Mac's microphone did not start (", 1, 3, "a start that fails")
    m.silent(1, "a start that fails")
    m.record(False)
    m.format(F44100)
    m.state("1")
    m.record(True)
    m.tone(3, "the guest's other format")
    time.sleep(0.5)
    if m.last_word() != "works again":
        raise Failed("the microphone records, and the last word in qemu.log is %r" % m.last_word())
    print("ok: a start that fails, the guest's other format, a start that works: qemu.log says so")

    # Refused starts wait 1, 2, 4, then 8 s; what must not wait has to come in the last of these.
    def refused(starts_before):
        m.until(STARTS, starts_before + 1, 3, "a microphone that refuses")
        first = time.monotonic()
        m.until(STARTS, starts_before + 4, 20, "a microphone that refuses")
        last = time.monotonic()
        if last - first < 6.5:
            raise Failed("a microphone that refuses was started 4 times in %.1f s" % (last - first))
        return last + 7.5, last - first

    def not_waited(due, what):
        if time.monotonic() > due:
            raise Failed(what + " waited for the refused microphone's next start")

    m.record(False)
    m.state("f")
    before = m.count(STARTS)
    m.record(True)
    due, took = refused(before)
    m.state("2")
    m.hears(20000, 26000, 9, "another input while one is refused")
    not_waited(due, "another input")
    before = m.count(STARTS)
    m.state("f")
    due, _ = refused(before)
    m.hears(20000, 26000, 1, "the old input while the new one is refused")
    stopped = m.count(STOPPED2)
    m.state("g")
    m.until(STOPPED2, stopped + 1, 9, "the old input's IO stopped while the new one is refused")
    not_waited(due, "the loss of the old input")
    before = m.count(STARTS)
    m.record(False)
    m.record(True)
    m.until(STARTS, before + 1, 9, "a new recording after refused starts")
    not_waited(due, "a new recording")
    print("ok: a microphone that refuses: started 4 times in %.1f s; another input, the old one's loss and a new "
          "recording did not wait for its next start" % took)


def run_closing(m):
    m.boot()
    for i in range(20):
        m.record(True)
        time.sleep(0.005 * i)                           # before, in and after the start's 100 ms
        m.record(False)
        m.format(F44100 if i % 2 else F48000)
    m.record(True)
    m.tone(3, "a recording after 20 voices that ended")
    m.record(False)
    time.sleep(0.5)
    starts, stops = m.count(STARTS), m.count(STOPPED)
    if starts != stops or starts < 5:
        raise Failed("%d microphones started, %d stopped" % (starts, stops))
    print("ok: 20 voices that end around a start: %d microphones started, all stopped" % starts)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--qemu", required=True)
    ap.add_argument("--mic", required=True, help="slow-capture-start.c, built")
    args = ap.parse_args()
    for case, start_ms, voices in ((run, 500, ""), (run_closing, 100, ",in.fixed-settings=off")):
        with tempfile.TemporaryDirectory(prefix="mac-mic-", dir="/tmp") as work:
            m, problem = None, None
            try:
                m = Machine(args.qemu, args.mic, work, start_ms, voices)
                case(m)
            except (Failed, OSError) as error:
                problem = str(error)
            if m:
                code = m.close()
                if not problem and code != 0:
                    problem = "QEMU ended with %s" % code
            if problem:
                print("mac-mic-qemu: FAIL: " + problem)
                log = os.path.join(work, "qemu.log")
                if os.path.exists(log):
                    with open(log, errors="replace") as f:
                        print("--- qemu.log ---\n" + f.read()[-4000:])
                return 1
    print("mac-mic-qemu: all ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
