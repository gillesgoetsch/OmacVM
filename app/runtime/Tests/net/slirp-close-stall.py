#!/usr/bin/env python3
"""A real QEMU's -netdev user (libslirp) while the Mac holds back close().

The rig of slirp-udp-stall.py: no guest and no CPU, this script sends the
guest's Ethernet frames, so they take the VM's path (QEMU's main loop, holding
the BQL -> net_slirp_receive -> tcp_input -> tcp_close). It opens TCP
connections to a listener on this Mac and resets them; close-stall-inject.dylib
makes each close() wait like XNU's soclose() with a content filter attached.

Cases (--case):
  fixed  the main loop answers QMP and ping during the waits, every socket is
         still closed, a host forward's port can be bound again at once, also
         while the close of a connection it accepted waits, and QEMU quits at
         once with closes waiting.
  flood  a guest that opens and resets connections as fast as it can, with the
         descriptors QEMU may have cut to FILES: the closes that wait never take
         the last ones, so a host forward still takes a connection and QEMU's
         CPU stays idle, the guest's next connection gets no refusal, and once
         the closes are through it works again.
  hang   one connection on a runtime without the fix: QMP must be held up.
"""
import argparse
import importlib.util
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("slirp_udp_stall", os.path.join(here, "slirp-udp-stall.py"))
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)

CONNECTIONS = 20
FLOOD = 700
FILES = 512
STALL_MS = 1000
SYN, RST, ACK = 0x02, 0x04, 0x10


def fail(msg, rig):
    print("slirp-close-stall: FAIL: " + msg)
    print("--- qemu.log ---")
    print(rig.logged()[-4000:])
    return 1


def tcp_frame(rig, sport, dport, seq, ack, flags):
    tcp = struct.pack("!HHIIBBHHH", sport, dport, seq, ack, 5 << 4, flags, 65535, 0, 0)
    pseudo = base.GUEST_IP + base.GATEWAY_IP + struct.pack("!BBH", 0, 6, len(tcp))
    tcp = tcp[:16] + struct.pack("!H", base.checksum(pseudo + tcp)) + tcp[18:]
    return base.ether(rig.gw_mac, 0x0800, base.ipv4(base.GATEWAY_IP, 6, tcp, sport & 0xFFFF))


def connect(rig, sport, dport, timeout=3.0):
    """The guest's handshake; returns the sequence number to go on with."""
    rig.send(tcp_frame(rig, sport, dport, 1000, 0, SYN))
    frame = rig.expect(lambda f: len(f) >= 54 and f[12:14] == b"\x08\x00" and f[23] == 6
                       and struct.unpack("!HH", f[34:38]) == (dport, sport)
                       and f[47] & (SYN | ACK) == SYN | ACK, timeout)
    if not frame:
        return None
    peer = struct.unpack("!I", frame[38:42])[0]
    rig.send(tcp_frame(rig, sport, dport, 1001, peer + 1, ACK))
    return 1001


def closes(path):
    try:
        with open(path) as f:
            return f.read().split()
    except FileNotFoundError:
        return []


def free_port():
    probe = socket.create_server(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    return port


def forward(rig, port, add=True):
    """Add or remove a host forward; returns what went wrong."""
    command = ("hostfwd_add u0 tcp:127.0.0.1:%d-:22" if add else "hostfwd_remove u0 tcp:127.0.0.1:%d") % port
    reply = rig.qmp.call("human-monitor-command", timeout=2.0, **{"command-line": command}).get("return", "")
    if "ould not" in reply or "nvalid" in reply or "not found" in reply:
        return "%s: %s" % (command, reply.strip())
    return None


def called(rig, port, source=0, timeout=2.0):
    """The Mac connects to the host forward PORT: its socket, and slirp's SYN to the guest."""
    client = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    client.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    client.bind(("127.0.0.1", source))
    client.settimeout(timeout)
    client.connect(("127.0.0.1", port))
    syn = rig.expect(lambda f: len(f) >= 54 and f[12:14] == b"\x08\x00" and f[23] == 6
                     and struct.unpack("!H", f[36:38])[0] == 22 and f[47] & (SYN | ACK) == SYN, timeout)
    return client, syn


def forward_again(rig, source):
    """Remove and add the same host forward: the port must be free at once, also while the close() of a connection
    it accepted waits (SOURCE, its client's port, is one of those that wait)."""
    port = free_port()
    for _ in range(5):
        problem = forward(rig, port) or forward(rig, port, add=False)
        if problem:
            return problem
    problem = forward(rig, port)
    if problem:
        return problem
    client, syn = called(rig, port, source)
    if not syn:
        return "the guest saw no connection to it"
    sport, seq = struct.unpack("!H", syn[34:36])[0], struct.unpack("!I", syn[38:42])[0]
    rig.send(tcp_frame(rig, 22, sport, 0, seq + 1, RST | ACK))
    time.sleep(0.2)
    waiting = closes(os.environ["CLOSE_STALL_LOG"])
    if waiting.count("begin") != waiting.count("end") + 1:
        return "the accepted connection's close did not wait: the test saw nothing"
    problem = forward(rig, port, add=False) or forward(rig, port)
    client.close()
    return problem


def quits(rig):
    """The seconds QEMU takes to quit."""
    started = time.monotonic()
    rig.qmp.sock.sendall(b'{"execute": "quit"}\n')
    rig.proc.wait(20)
    return time.monotonic() - started


def cpu(rig):
    """QEMU's CPU seconds so far."""
    clock = subprocess.run(["ps", "-o", "cputime=", "-p", str(rig.proc.pid)], capture_output=True, text=True).stdout
    seconds = 0.0
    for part in clock.strip().split(":"):
        seconds = seconds * 60 + float(part)
    return seconds


def flood(rig, port):
    """What the flood case checks; returns what went wrong."""
    host = free_port()
    problem = forward(rig, host)
    if problem:
        return problem
    opened = 0
    started = time.monotonic()
    for i in range(FLOOD):
        sport = 20000 + i
        rig.send(tcp_frame(rig, sport, port, 1000, 0, SYN))
        frame = rig.expect(lambda f: len(f) >= 42 and f[12:14] == b"\x08\x00", 0.02 if i > FILES / 2 else 3.0)
        if not frame:
            continue
        if frame[23] != 6:
            return "connection %d was refused (ICMP type %d code %d), not left to try again" % (i, frame[34], frame[35])
        opened += 1
        rig.send(tcp_frame(rig, sport, port, 1001, 0, RST))
    took = time.monotonic() - started
    if opened < FILES / 2 or opened == FLOOD:
        return "%d of %d connections opened: not the flood this test wants" % (opened, FLOOD)
    if not rig.responsive():
        return "QMP stopped answering"
    before = cpu(rig)
    try:
        client, syn = called(rig, host)
    except OSError as problem:
        return "the host forward took no connection: %s" % problem
    if not syn:
        return "the host forward's connection did not reach the guest"
    time.sleep(1)
    busy = cpu(rig) - before
    if busy > 0.5:
        return "QEMU used %.1f s of CPU in a second" % busy
    client.close()
    deadline = time.monotonic() + 60
    while connect(rig, 30000, port, timeout=1.0) is None:
        if time.monotonic() > deadline:
            return "no new connection opened after the flood"
    print("slirp-close-stall: flood ok: %d of %d connections in %.1f s with %d descriptors, host forward answered, "
          "%.2f s of CPU in the next second, a new connection %.1f s after the flood"
          % (opened, FLOOD, took, FILES, busy, time.monotonic() - started - took))
    return None


def run(case, args, work):
    server = socket.create_server(("127.0.0.1", 0), backlog=128)
    port = server.getsockname()[1]
    accepted = []

    def accept():
        while True:
            try:
                client = server.accept()[0]
                if case == "flood":
                    client.close()
                else:
                    accepted.append(client)
            except OSError:
                return
    threading.Thread(target=accept, daemon=True).start()
    source = free_port()
    log = os.path.join(work, "close.log")
    os.environ.update(CLOSE_STALL_PORT="%d,%d" % (port, source), CLOSE_STALL_MS=str(STALL_MS), CLOSE_STALL_LOG=log)
    os.environ.pop("OMACVM_SLIRP_HOST_PORTS", None)
    rig = base.Rig(args.qemu, args.inject, "kernel", 1, work, files=FILES if case == "flood" else None)
    try:
        problem = base.ready(rig)
        if problem:
            return fail(problem, rig)
        if case == "flood":
            problem = flood(rig, port)
            return fail(problem, rig) if problem else 0
        count = 1 if case == "hang" else CONNECTIONS
        guests = []
        for i in range(count):
            seq = connect(rig, 41000 + i, port)
            if seq is None:
                return fail("connection %d did not open" % i, rig)
            guests.append((41000 + i, seq))
        for sport, seq in guests:
            rig.send(tcp_frame(rig, sport, port, seq, 0, RST))
        started = time.monotonic()
        worst = 0.0
        while time.monotonic() - started < 1.5:
            t = time.monotonic()
            if not rig.responsive(timeout=count * STALL_MS / 1000 + 5):
                return fail("QMP stopped answering", rig)
            worst = max(worst, time.monotonic() - t)
            time.sleep(0.01)
        if case == "hang":
            if worst < STALL_MS / 1000 * 0.7:
                return fail("QMP was held up only %.0f ms: this runtime does not freeze (has it the fix?)" % (worst * 1000), rig)
            print("slirp-close-stall: hang reproduced: one close() held QMP up for %.0f ms (old freeze)" % (worst * 1000))
            return 0
        if worst > 0.25:
            return fail("the main loop was held up for %.0f ms" % (worst * 1000), rig)
        if not closes(log).count("begin"):
            return fail("no close() waited: the test saw nothing", rig)
        if not rig.ping(2):
            return fail("slirp stopped answering ping", rig)
        deadline = time.monotonic() + count * STALL_MS / 1000 + 5
        while closes(log).count("end") < count and time.monotonic() < deadline:
            time.sleep(0.05)
        took = time.monotonic() - started
        if closes(log).count("end") != count:
            return fail("%d of %d sockets closed" % (closes(log).count("end"), count), rig)
        problem = forward_again(rig, source)
        if problem:
            return fail("a host forward's port was not free again: " + problem, rig)
        for i in range(count):
            seq = connect(rig, 42000 + i, port)
            if seq is None:
                return fail("connection %d did not open again" % i, rig)
            rig.send(tcp_frame(rig, 42000 + i, port, seq, 0, RST))
        quit_took = quits(rig)
        if quit_took > 3:
            return fail("QEMU took %.1f s to quit with closes waiting" % quit_took, rig)
        print("slirp-close-stall: fixed ok: %d closes of %d ms each, main loop held up at most %.0f ms, "
              "all closed after %.1f s, host forward re-added, quit in %.1f s with closes waiting"
              % (count, STALL_MS, worst * 1000, took, quit_took))
        return 0
    finally:
        rig.close()
        server.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--qemu", required=True)
    ap.add_argument("--inject", required=True)
    ap.add_argument("--case", choices=["fixed", "flood", "hang"], required=True)
    args = ap.parse_args()
    work = tempfile.mkdtemp(prefix="slirp-close.")
    try:
        return run(args.case, args, work)
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
