"""Offline test of the Mac's box in the VM (src/bridge/guest/omacvm-mac-monitor):
the box itself, and the program on a pseudo-terminal against a made-up omacvm-bridge.
  python3 -I mac-monitor.py <omacvm-mac-monitor>"""
import fcntl, importlib.machinery, importlib.util, json, os, pty, re, select, struct, sys, tempfile, termios, time

MONITOR = os.path.abspath(sys.argv[1])
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("monitor", MONITOR)
monitor = importlib.util.module_from_spec(importlib.util.spec_from_loader("monitor", loader))
loader.exec_module(monitor)

THEME = 'theme[main_bg]="#101010"\ntheme[main_fg]="200 200 200"\ntheme[title]="#ee"\n' + "".join(
    f'theme[{n}_{s}]="{c}"\n' for n in ("cpu", "temp", "used", "cached") for s, c in (("start", "#000000"), ("mid", ""), ("end", "#ff0000")))
BUSY = {"cpu": {"load": 7}, "gpu": {"load": 98, "watts": 20.13, "celsius": 71}, "memory": {"used": 41 * 2**30, "total": 64 * 2**30},
        "watts": 44.2, "fans": [{"rpm": 5200, "max": 8400}, {"rpm": 5410, "max": 9072}]}
failed = 0


def check(what, ok, got=""):
    global failed
    print(("ok   " if ok else "FAIL ") + what + ("" if ok else f": got {got!r}"))
    failed |= not ok


def plain(text):
    return re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", text)


def box(data, width=120, height=9, loads=(98,)):
    return [plain(l) for l in monitor.draw(monitor.Theme(THEME), data, loads, 20.13, width, height)]


def row(lines, label):
    return next((" ".join(re.sub("■", "", l.split(label, 1)[1]).strip("│ ").split()) for l in lines if label in l), None)


lines = box(BUSY)
check("the box fills its place", len(lines) == 9 and {len(l) for l in lines} == {120}, [len(l) for l in lines])
check("GPU: load and temperature", row(lines, "│GPU") == "98% 71°C", row(lines, "│GPU"))
check("PWR: the GPU's watts and the Mac's", row(lines, "│PWR") == "20.1W Mac 44.2W", row(lines, "│PWR"))
check("MEM", row(lines, "│MEM") == "64% 41.0/64 GiB", row(lines, "│MEM"))
check("FAN: the faster one's share, both speeds", row(lines, "│FAN") == "62% 5200 5410 rpm", row(lines, "│FAN"))
air = {k: v for k, v in BUSY.items() if k != "fans"} | {"gpu": {"load": 0, "watts": 0}}
check("a Mac without fans has no such row", row(box(air), "│FAN") is None)
check("a GPU without a temperature shows none", row(box(air), "│GPU") == "0%", row(box(air), "│GPU"))
still = BUSY | {"fans": [{"rpm": 0, "max": 8400}]}
half = {"gpu": {"celsius": 71}, "watts": 44.2}
check("a macOS without the GPU's counters: its temperature and the Mac's power", (row(box(half), "│GPU"), row(box(half), "│PWR")) == ("71°C", "Mac 44.2W"), box(half))
check("fans that stand still", row(box(still), "│FAN") == "0% off", row(box(still), "│FAN"))
for size in ((50, 3), (60, 5), (200, 30)):
    b = box(BUSY, *size)
    check("the box at %d x %d" % size, len(b) == size[1] and {len(l) for l in b} == {size[0]}, b)
theme = monitor.Theme(THEME)
check("a gradient without a middle", theme.at("cpu", 50) == "\033[38;2;128;0;0m", theme.at("cpu", 50))
check("no background when btop has none", monitor.Theme(THEME, False).base == monitor.RESET)
none = monitor.Theme("")
check("no theme at all: a full bar still differs from an empty one", none.at("cpu", 100) != none.fg("meter_bg"))


def run(bridge, wanted, keys=b"", args=()):
    """The program with a made-up omacvm-bridge (a line of shell): its exit code once it said WANTED, and what it said."""
    with tempfile.TemporaryDirectory() as t:
        with open(t + "/omacvm-bridge", "w") as f:
            f.write("#!/bin/bash\n[[ $1 == sensors ]] || exit 9\n" + bridge + "\n")
        os.chmod(t + "/omacvm-bridge", 0o755)
        pid, fd = pty.fork()
        if pid == 0:
            os.environ.update(PATH=t + ":" + os.environ["PATH"], HOME=t, TERM="xterm-256color")
            os.execv(sys.executable, [sys.executable, MONITOR, *args])
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 9, 120, 0, 0))
        said, end, sent, silent = "", time.monotonic() + 20, False, False
        while time.monotonic() < end:
            if fd in select.select([fd], [], [], 0.2)[0]:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:   # Linux: the other end closed
                    chunk = b""
                if not chunk:
                    break
                said += plain(chunk.decode(errors="replace"))
                silent |= "does not answer" in said
            if wanted in said and keys and not sent:
                os.write(fd, keys)
                sent = True
        else:
            os.kill(pid, 9)
        status = os.waitpid(pid, 0)[1]
        os.close(fd)
        return wanted in said and silent == (wanted == "does not answer"), os.waitstatus_to_exitcode(status)


answer = json.dumps(BUSY)
check("the Bridge's answer, then q", run(f"echo '{answer}'; echo", "5200 5410 rpm", b"q") == (True, 0))   # the client ends with an empty line
check("a Bridge from before it", run("""echo '{"error": "not found"}'; exit 22""", "too old", b"q") == (True, 0))
check("a Bridge that refuses the VM", run("""echo '{"error": "unauthorized"}'; exit 22""", "does not answer", b"q") == (True, 0))
check("no Bridge", run("exit 1", "does not answer", b"q") == (True, 0))
check("another command, until it ends", run("", "5200 5410 rpm", args=("sh", "-c", f"echo '{answer}'; sleep 1")) == (True, 1))
with tempfile.TemporaryDirectory() as t:
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(sys.executable, [sys.executable, MONITOR, "sh", "-c", f"trap '' HUP; echo $$ > {t}/new; mv {t}/new {t}/pid; while :; do sleep 0.1; done"])
    end = time.monotonic() + 20
    while not os.path.exists(t + "/pid") and time.monotonic() < end:
        time.sleep(0.05)
    os.close(fd)
    os.waitpid(pid, 0)
    with open(t + "/pid") as f:
        source = int(f.read())
    alive = True
    while alive and time.monotonic() < end:
        time.sleep(0.05)
        try:
            os.kill(source, 0)
        except ProcessLookupError:
            alive = False
    check("the window closes: nothing runs on", not alive)
sys.exit(failed)
