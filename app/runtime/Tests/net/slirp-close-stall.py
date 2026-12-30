#!/usr/bin/env python3
"""A real QEMU's -netdev user (libslirp) while the Mac holds back close().

The rig of slirp-udp-stall.py: no guest and no CPU, this script sends the
guest's Ethernet frames, so they take the VM's path (QEMU's main loop, holding
the BQL -> net_slirp_receive -> tcp_input -> tcp_close). It opens TCP
connections to a listener on this Mac and resets them; close-stall-inject.dylib
makes each close() wait like XNU's soclose() with a content filter attached.

Cases (--case):
  fixed  the main loop answers QMP and ping during the waits, every socket is
         still closed, and a host forward's port can be bound again at once.
  hang   the same on a runtime without the fix: QMP must be held up.
"""
import argparse
import importlib.util
import os
import shutil
import socket
import struct
import sys
import tempfile
import threading
import time

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("slirp_udp_stall", os.path.join(here, "slirp-udp-stall.py"))
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)

CONNECTIONS = 20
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


def connect(rig, sport, dport):
    """The guest's handshake; returns the sequence number to go on with."""
    rig.send(tcp_frame(rig, sport, dport, 1000, 0, SYN))
    frame = rig.expect(lambda f: len(f) >= 54 and f[12:14] == b"\x08\x00" and f[23] == 6
                       and struct.unpack("!HH", f[34:38]) == (dport, sport)
                       and f[47] & (SYN | ACK) == SYN | ACK, 3.0)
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


def forward_again(rig):
    """Remove and add the same host forward: the port must be free at once."""
    probe = socket.create_server(("127.0.0.1", 0))
    port = probe.getsockname()[1]
    probe.close()
    for _ in range(5):
        for command in ("hostfwd_add u0 tcp:127.0.0.1:%d-:22" % port, "hostfwd_remove u0 tcp:127.0.0.1:%d" % port):
            reply = rig.qmp.call("human-monitor-command", timeout=2.0, **{"command-line": command}).get("return", "")
            if "ould not" in reply or "nvalid" in reply or "not found" in reply:
                return "%s: %s" % (command, reply.strip())
    return None


def run(case, args, work):
    server = socket.create_server(("127.0.0.1", 0), backlog=128)
    port = server.getsockname()[1]
    accepted = []

    def accept():
        while True:
            try:
                accepted.append(server.accept()[0])
            except OSError:
                return
    threading.Thread(target=accept, daemon=True).start()
    log = os.path.join(work, "close.log")
    os.environ.update(CLOSE_STALL_PORT=str(port), CLOSE_STALL_MS=str(STALL_MS), CLOSE_STALL_LOG=log)
    os.environ.pop("OMACVM_SLIRP_HOST_PORTS", None)
    rig = base.Rig(args.qemu, args.inject, "kernel", 1, work)
    try:
        problem = base.ready(rig)
        if problem:
            return fail(problem, rig)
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
        problem = forward_again(rig)
        if problem:
            return fail("a host forward's port was not free again: " + problem, rig)
        print("slirp-close-stall: fixed ok: %d closes of %d ms each, main loop held up at most %.0f ms, "
              "all closed after %.1f s, host forward re-added" % (count, STALL_MS, worst * 1000, took))
        return 0
    finally:
        rig.close()
        server.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--qemu", required=True)
    ap.add_argument("--inject", required=True)
    ap.add_argument("--case", choices=["fixed", "hang"], required=True)
    args = ap.parse_args()
    work = tempfile.mkdtemp(prefix="slirp-close.")
    try:
        return run(args.case, args, work)
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
