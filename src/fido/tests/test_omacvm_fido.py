#!/usr/bin/env python3
# From try-omarchy (github.com/omacom/try-omarchy), MIT, (c) Try Omarchy contributors.
# Origin: guest/package/tests/test_fido.py (PR #406), the relay's tests rewritten
# for the key taken only while an app uses it.
"""The security key's VM side (src/fido/guest/omacvm-fido) without a VM: the
frames, UHID's reports, setup order, the relay's three states, its I/O loop's
retries and what it leaves on the wire when stopped.
  python3 src/fido/tests/test_omacvm_fido.py      (CI: the guest job)"""
import errno
import importlib.machinery
import importlib.util
from pathlib import Path
import socket
import struct
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import call, patch


HERE = Path(__file__).resolve().parent
HELPER = HERE.parent / "guest" / "omacvm-fido"
loader = importlib.machinery.SourceFileLoader("omacvm_fido", str(HELPER))
spec = importlib.util.spec_from_loader(loader.name, loader)
bridge = importlib.util.module_from_spec(spec)
loader.exec_module(bridge)
NONCE = bytes(range(16))
PORT, UHID = 11, 12


def read_exact(peer, count):
    result = bytearray()
    while len(result) < count:
        part = peer.recv(count - len(result))
        if not part:
            raise ConnectionError("Synthetic peer disconnected")
        result.extend(part)
    return bytes(result)


def output_event(report):
    return struct.pack("<I", 6) + report.ljust(4096, b"\0") + struct.pack("<HB", len(report), 1)


def uhid_event(kind, request_id=0):
    return struct.pack("<II", kind, request_id) + bytes(64)


def input_event(report):
    return call(UHID, 12, struct.pack("<H", 64) + report)


class FIDOFrames(unittest.TestCase):
    def test_greeting_and_every_transport_split(self):
        self.assertEqual(bridge.message(bridge.HELLO, NONCE), b"\x7eTOFD\x02\x01\0\x10" + NONCE + b"\x7f")
        packets = [(bridge.READY, NONCE), (bridge.REPORT, bytes(range(64))), (bridge.PONG, b"")]
        stream = b"".join(bridge.message(*packet) for packet in packets)
        for split in range(len(stream) + 1):
            reader = bridge.FrameReader()
            self.assertEqual(reader.feed(stream[:split]) + reader.feed(stream[split:]), packets)
            reader.finish()

    def test_invalid_headers_fail_without_waiting_for_the_payload(self):
        for value in (b"XXXX\x01\x01\0\0", b"TOFD\x02\x01\0\0", b"TOFD\x01\x07\0\0",
                      b"TOFD\x01\x03\xff\xff", b"TOFD\x01\x03\0\x3f", b"TOFD\x01\x01\0\x01"):
            with self.assertRaises(ValueError):
                bridge.FrameReader().feed(bridge.record(value))
        reader = bridge.FrameReader()
        reader.feed(b"\x7eTOFD")
        with self.assertRaises(ConnectionError):
            reader.finish()

    def test_reports_normalize_only_the_unnumbered_hid_layout(self):
        packet = bytes(range(64))
        self.assertEqual(bridge.output_report(output_event(packet)), packet)
        self.assertEqual(bridge.output_report(output_event(b"\0" + packet)), packet)
        for bad in (output_event(bytes(63)), output_event(b"\x01" + packet), output_event(packet)[:-1]):
            with self.assertRaises(ValueError):
                bridge.output_report(bad)

    def test_uhid_writes_are_complete_events(self):
        with patch.object(bridge.os, "write", return_value=1):
            with self.assertRaisesRegex(OSError, "Short UHID"):
                bridge.emit(UHID, 11, b"payload")

    def test_the_device_is_the_ctaphid_descriptor_on_usb(self):
        with patch.object(bridge, "emit") as emit:
            bridge.create_device(UHID)
        (fd, kind, payload), = [c.args for c in emit.call_args_list]
        self.assertEqual((fd, kind), (UHID, 11))
        name, phys, uniq, size, bus, vendor, product, version, country = struct.unpack_from(
            "<128s64s64sHHIIII", payload)
        self.assertEqual((name.rstrip(b"\0"), phys.rstrip(b"\0"), uniq.rstrip(b"\0")),
                         (b"Mac FIDO key", b"omacvm", b"omacvm-fido"))
        self.assertEqual((size, bus, vendor, product, version, country), (34, 3, 0, 0, 1, 0))
        self.assertEqual(payload[struct.calcsize("<128s64s64sHHIIII"):], bridge.DESCRIPTOR)
        self.assertEqual(len(bridge.DESCRIPTOR), 34)


class FIDOStates(unittest.TestCase):
    """The relay's states, driven without I/O."""

    def setUp(self):
        self.now = 0.0
        self.nonces = iter([NONCE, bytes(reversed(NONCE)), bytes(16), bytes([7]) * 16])
        self.relay = bridge.Relay(clock=lambda: self.now, nonce=lambda: next(self.nonces))

    def frames(self):
        sent = bridge.FrameReader().feed(bytes(self.relay.outgoing))
        self.relay.outgoing.clear()
        return sent

    def test_idle_sends_nothing_until_an_app_writes(self):
        self.relay.uhid(uhid_event(bridge.UHID_START))
        self.relay.uhid(uhid_event(bridge.UHID_OPEN))
        self.relay.tick()
        self.assertEqual((self.relay.state, self.frames(), self.relay.timeout()), (bridge.IDLE, [], None))
        report = bytes(range(64))
        self.relay.uhid(output_event(report))
        self.assertEqual(self.relay.state, bridge.NEGOTIATING)
        self.assertEqual(self.frames(), [(bridge.HELLO, NONCE)])
        self.relay.host(bridge.message(bridge.READY, NONCE))
        self.assertEqual(self.relay.state, bridge.ACTIVE)
        self.assertEqual(self.frames(), [(bridge.REPORT, report)])

    def test_stale_answers_cannot_activate_a_negotiation(self):
        self.relay.uhid(output_event(bytes(64)))
        self.frames()
        for stale in (bridge.message(bridge.READY, bytes(reversed(NONCE))),
                      bridge.message(bridge.REPORT, bytes(64)), bridge.message(bridge.PONG)):
            self.relay.host(stale)
            self.assertEqual((self.relay.state, self.relay.events, self.frames()), (bridge.NEGOTIATING, [], []))

    def test_a_refusal_drops_the_held_reports(self):
        self.relay.uhid(output_event(bytes(64)))
        self.relay.uhid(output_event(bytes([1]) * 64))
        self.frames()
        self.relay.host(bridge.message(bridge.BYE))
        self.assertEqual((self.relay.state, bytes(self.relay.pending)), (bridge.IDLE, b""))
        self.relay.host(bridge.message(bridge.READY, NONCE))
        self.assertEqual(self.frames(), [(bridge.BYE, b"")], "a late READY is let go")
        report = bytes([2]) * 64
        self.relay.uhid(output_event(report))
        self.assertEqual(self.frames(), [(bridge.HELLO, bytes(reversed(NONCE)))], "a fresh nonce")
        self.relay.host(bridge.message(bridge.READY, bytes(reversed(NONCE))))
        self.assertEqual(self.frames(), [(bridge.REPORT, report)])

    def test_a_silent_mac_ends_the_negotiation(self):
        self.relay.uhid(output_event(bytes(64)))
        self.frames()
        self.now = bridge.HANDSHAKE - .01
        self.relay.tick()
        self.assertEqual(self.relay.state, bridge.NEGOTIATING)
        self.now = bridge.HANDSHAKE
        self.relay.tick()
        self.assertEqual((self.relay.state, self.frames(), bytes(self.relay.pending)),
                         (bridge.IDLE, [(bridge.BYE, b"")], b""))

    def test_held_reports_are_bounded(self):
        self.relay.uhid(output_event(bytes(64)))
        for _ in range(400):
            self.relay.uhid(output_event(bytes([0x7e]) * 64))
            self.assertLessEqual(len(self.relay.outgoing) + len(self.relay.pending), bridge.QUEUE_LIMIT)

    def test_active_relays_heartbeats_and_releases_after_the_last_close(self):
        self.relay.uhid(output_event(bytes(64)))
        self.relay.host(bridge.message(bridge.READY, NONCE))
        self.frames()
        answer = bytes(range(64, 128))
        self.relay.host(bridge.message(bridge.REPORT, answer))
        self.assertEqual(self.relay.events, [(12, struct.pack("<H", 64) + answer)])
        self.now = bridge.HEARTBEAT
        self.relay.tick()
        self.assertEqual(self.frames(), [(bridge.PING, b"")])
        self.relay.uhid(uhid_event(bridge.UHID_CLOSE))
        self.now += bridge.IDLE_RELEASE - .01
        self.relay.uhid(uhid_event(bridge.UHID_OPEN))
        self.now += 1
        self.relay.tick()
        self.assertEqual(self.relay.state, bridge.ACTIVE, "an open in time keeps the key")
        self.relay.host(bridge.message(bridge.PONG))
        self.relay.uhid(uhid_event(bridge.UHID_CLOSE))
        self.now += bridge.IDLE_RELEASE
        self.relay.tick()
        self.assertEqual((self.relay.state, self.frames()), (bridge.IDLE, [(bridge.PING, b""), (bridge.BYE, b"")]))

    def test_a_close_while_negotiating_releases_too(self):
        self.relay.uhid(output_event(bytes(64)))
        self.relay.uhid(uhid_event(bridge.UHID_CLOSE))
        self.frames()
        self.relay.host(bridge.message(bridge.READY, NONCE))
        self.assertEqual(self.frames(), [(bridge.REPORT, bytes(64))])
        self.now = bridge.IDLE_RELEASE
        self.relay.tick()
        self.assertEqual((self.relay.state, self.frames()), (bridge.IDLE, [(bridge.BYE, b"")]))

    def test_the_mac_letting_go_or_going_silent_ends_an_active_relay(self):
        self.relay.uhid(output_event(bytes(64)))
        self.relay.host(bridge.message(bridge.READY, NONCE))
        with self.assertRaisesRegex(ConnectionError, "released"):
            self.relay.host(bridge.message(bridge.BYE))
        self.setUp()
        self.relay.uhid(output_event(bytes(64)))
        self.relay.host(bridge.message(bridge.READY, NONCE))
        self.now = bridge.LEASE
        with self.assertRaisesRegex(ConnectionError, "lease"):
            self.relay.tick()

    def test_wrong_direction_messages_end_the_relay(self):
        for active in (False, True):
            for kind, payload in ((bridge.HELLO, NONCE), (bridge.PING, b"")):
                self.setUp()
                if active:
                    self.relay.uhid(output_event(bytes(64)))
                    self.relay.host(bridge.message(bridge.READY, NONCE))
                with self.assertRaises(ValueError):
                    self.relay.host(bridge.message(kind, payload))
        self.setUp()
        self.relay.uhid(output_event(bytes(64)))
        self.relay.host(bridge.message(bridge.READY, NONCE))
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.relay.host(bridge.message(bridge.READY, NONCE))

    def test_control_requests_fail_in_every_state(self):
        for prepare in ([], [output_event(bytes(64))]):
            self.setUp()
            for event in prepare:
                self.relay.uhid(event)
            self.relay.uhid(uhid_event(bridge.UHID_GET_REPORT, 7))
            self.relay.uhid(uhid_event(bridge.UHID_SET_REPORT, 8))
            self.assertEqual(self.relay.events, [(10, struct.pack("<IHH", 7, errno.EIO, 0)),
                                                 (14, struct.pack("<IH", 8, errno.EIO))])
        with self.assertRaisesRegex(ValueError, "Truncated"):
            self.relay.uhid(struct.pack("<I", bridge.UHID_GET_REPORT))
        with self.assertRaisesRegex(OSError, "closed"):
            self.relay.uhid(b"")


class FIDORelay(unittest.TestCase):
    def test_real_socket_transport_negotiates_on_the_first_report(self):
        host, port = socket.socketpair()
        kernel, uhid = socket.socketpair()
        host.settimeout(2)
        kernel.settimeout(2)
        port.setblocking(False)
        failures = []
        original_read = bridge.os.read

        def read_device(fd, count):
            if fd == uhid.fileno():
                return read_exact(uhid, 4103)
            return original_read(fd, count)

        def run():
            try:
                with patch.object(bridge.os, "read", side_effect=read_device):
                    bridge.relay(port.fileno(), uhid.fileno(), nonce=lambda: NONCE)
            except BaseException as error:
                failures.append(error)

        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        try:
            packet = bytes(range(64))
            kernel.send(output_event(b"\0" + packet))
            hello = bridge.message(bridge.HELLO, NONCE)
            self.assertEqual(read_exact(host, len(hello)), hello)
            host.sendall(bridge.message(bridge.READY, NONCE)[:3])
            host.sendall(bridge.message(bridge.READY, NONCE)[3:])
            frame = bridge.message(bridge.REPORT, packet)
            self.assertEqual(read_exact(host, len(frame)), frame)
            host.sendall(frame[:13])
            host.sendall(frame[13:] + frame)
            for _ in range(2):
                self.assertEqual(read_exact(kernel, 70), struct.pack("<IH", 12, 64) + packet)
            host.sendall(bridge.message(bridge.BYE))
            worker.join(2)
            self.assertFalse(worker.is_alive())
            self.assertEqual(len(failures), 1)
            self.assertIsInstance(failures[0], ConnectionError)
        finally:
            host.close()
            worker.join(2)
            port.close()
            kernel.close()
            uhid.close()

    def test_idle_waits_without_a_timeout(self):
        timeouts = []

        def wait(readable, writable, _, timeout):
            timeouts.append(timeout)
            return [PORT], [], []

        with patch.object(bridge.os, "read", side_effect=[bridge.message(bridge.REPORT, bytes(64)), b""]), \
                patch.object(bridge, "emit") as emit:
            with self.assertRaisesRegex(ConnectionError, "disconnected"):
                bridge.relay(PORT, UHID, nonce=lambda: NONCE, clock=lambda: 0, wait=wait)
            emit.assert_not_called()
        self.assertEqual(timeouts, [None, None])

    def test_host_backpressure_is_bounded(self):
        event = output_event(bytes(64))
        steps = [([UHID], [])] + [([PORT], [PORT])] + [([UHID], [PORT])] * 400

        def read(fd, _):
            return event if fd == UHID else bridge.message(bridge.READY, NONCE)

        def write(fd, data):
            if data.startswith(bridge.message(bridge.HELLO, NONCE)):
                return len(bridge.message(bridge.HELLO, NONCE))
            raise BlockingIOError(errno.EAGAIN, "retry")

        with patch.object(bridge.os, "read", side_effect=read), patch.object(bridge.os, "write", side_effect=write):
            with self.assertRaises(BufferError):
                bridge.relay(PORT, UHID, nonce=lambda: NONCE, clock=lambda: 0,
                             wait=lambda *_: (lambda r, w: (r, w, []))(*steps.pop(0)))


class FIDOSetup(unittest.TestCase):
    def test_setup_drops_privileges_before_handling_the_peer_and_always_releases_fds(self):
        calls = []
        identity = [0]
        account = SimpleNamespace(pw_uid=65534, pw_gid=65534)

        def setuid(uid):
            identity[0] = uid
            calls.append(("setuid", uid))

        def relay(*args):
            self.assertEqual(identity[0], 65534)
            self.assertEqual(calls, [("groups", []), ("setgid", 65534), ("setuid", 65534), ("wait", PORT), ("create", UHID)])
            raise ConnectionError("synthetic end")

        with patch.object(bridge.os, "geteuid", side_effect=lambda: identity[0]), \
                patch.object(bridge.os, "getuid", side_effect=lambda: identity[0]), \
                patch.object(bridge.pwd, "getpwnam", return_value=account), \
                patch.object(bridge.os, "open", side_effect=[PORT, UHID]), \
                patch.object(bridge, "create_device", side_effect=lambda fd: calls.append(("create", fd))), \
                patch.object(bridge, "wait_for_host", side_effect=lambda fd: calls.append(("wait", fd))), \
                patch.object(bridge.os, "setgroups", side_effect=lambda groups: calls.append(("groups", groups))), \
                patch.object(bridge.os, "setgid", side_effect=lambda gid: calls.append(("setgid", gid))), \
                patch.object(bridge.os, "setuid", side_effect=setuid), \
                patch.object(bridge, "relay", side_effect=relay), \
                patch.object(bridge.os, "write") as write, patch.object(bridge.os, "close") as close:
            with self.assertRaises(ConnectionError):
                bridge.main()
            write.assert_not_called()
            self.assertEqual([c.args[0] for c in close.call_args_list], [UHID, PORT])

    def test_the_unit_needs_its_port_and_the_rule_starts_it(self):
        service = (HELPER.parent / "omacvm-fido.service").read_text().splitlines()
        for line in ("ConditionPathExists=" + bridge.PORT, "ExecStartPre=+/usr/bin/modprobe uhid",
                     "ExecStart=/usr/local/lib/omacvm/omacvm-fido", "Restart=on-failure", "RestartSec=1",
                     "StartLimitIntervalSec=0", "NoNewPrivileges=yes", "PrivateTmp=yes", "ProtectHome=yes",
                     "ProtectSystem=strict", "RestrictAddressFamilies=AF_UNIX",
                     # The sandbox: only the switch to nobody, only its two devices, no network.
                     "CapabilityBoundingSet=CAP_SETUID CAP_SETGID", "DevicePolicy=closed", "DeviceAllow=/dev/uhid rw",
                     "DeviceAllow=char-virtio-portsdev rw", "PrivateNetwork=yes", "ProtectKernelModules=yes",
                     "SystemCallFilter=@system-service"):
            self.assertIn(line, service)
        # No User=: it opens root's two devices first, then drops itself.
        self.assertFalse([l for l in service if l.startswith("User=")])
        self.assertEqual(bridge.PORT, "/dev/virtio-ports/org.omacvm.fido")
        rules = (HELPER.parent / "70-omacvm-fido.rules").read_text()
        self.assertIn('ATTR{name}=="org.omacvm.fido", OWNER="root", GROUP="root", MODE="0600", '
                      'TAG+="systemd", ENV{SYSTEMD_WANTS}+="omacvm-fido.service"', rules)

    def test_a_missing_port_opens_nothing_else(self):
        with patch.object(bridge.os, "geteuid", return_value=0), \
                patch.object(bridge.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=65534)), \
                patch.object(bridge.os, "open", side_effect=FileNotFoundError()) as opened, \
                patch.object(bridge.os, "write") as written:
            with self.assertRaises(FileNotFoundError):
                bridge.main()
            self.assertEqual([c.args[0] for c in opened.call_args_list], [bridge.PORT])
            written.assert_not_called()

    def test_absent_host_is_awaited_with_backoff_before_the_device_exists(self):
        reads = iter([b"", b"", b"", b"", b"", b"", bridge.message(bridge.BYE)])

        def read(fd, _):
            self.assertEqual(fd, PORT)
            return next(reads)

        sleeps = []
        with patch.object(bridge.os, "read", side_effect=read):
            bridge.wait_for_host(PORT, sleep=sleeps.append)
        self.assertEqual(sleeps, [1, 2, 4, 8, 16, 30])
        with patch.object(bridge.os, "read", side_effect=BlockingIOError(errno.EAGAIN, "connected")):
            bridge.wait_for_host(PORT, sleep=sleeps.append)
        self.assertEqual(len(sleeps), 6)

    def test_unprivileged_invocation_does_not_open_a_device(self):
        with patch.object(bridge.os, "geteuid", return_value=1000), patch.object(bridge.os, "open") as opened:
            with self.assertRaises(PermissionError):
                bridge.main()
            opened.assert_not_called()


class Script:
    """A stand-in port (fd 11) and /dev/uhid (fd 12) for main(): `steps` are
    select's answers in turn, `reads` what each fd reads in turn."""

    def __init__(self, steps, reads, write=None):
        self.steps = list(steps)
        self.reads = {fd: list(values) for fd, values in reads.items()}
        self.write = write or (lambda _, data: len(data))

    def wait(self, readable, writable, *_):
        if not self.steps:
            raise KeyboardInterrupt("end of the script")
        r, w = self.steps.pop(0)
        return [fd for fd in r if fd in readable], [fd for fd in w if fd in writable], []

    def read(self, fd, _):
        value = self.reads[fd].pop(0)
        if isinstance(value, BaseException):
            raise value
        return value


def run_main(script, *, clock=lambda: 0):
    """main() against the script; returns (what it raised, emitted events, closed fds)."""
    original_relay = bridge.relay
    with patch.object(bridge.os, "geteuid", return_value=0), \
            patch.object(bridge.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=65534)), \
            patch.object(bridge.os, "open", side_effect=[PORT, UHID]), \
            patch.object(bridge, "create_device"), patch.object(bridge, "drop_privileges"), \
            patch.object(bridge, "wait_for_host"), \
            patch.object(bridge.os, "read", side_effect=script.read), \
            patch.object(bridge.os, "write", side_effect=script.write), \
            patch.object(bridge.os, "close") as closed, patch.object(bridge, "emit") as emitted, \
            patch.object(bridge, "relay", side_effect=lambda p, u: original_relay(
                p, u, clock=clock, wait=script.wait, nonce=lambda: NONCE)):
        try:
            bridge.main()
            raised = None
        except BaseException as error:
            raised = error
        return raised, emitted.call_args_list, [c.args[0] for c in closed.call_args_list]


class FIDOTransientIO(unittest.TestCase):
    def test_temporary_reads_keep_the_partial_frame(self):
        packet = bytes([0x7d, 0x7e, 0x7f, 0]) * 16
        frame = bridge.message(bridge.REPORT, packet)
        for error in (BlockingIOError(errno.EAGAIN, "retry"), InterruptedError(errno.EINTR, "retry")):
            with self.subTest(error=type(error).__name__):
                script = Script([([UHID], [])] + [([PORT], [PORT])] * 6,
                                {UHID: [output_event(bytes(64))],
                                 PORT: [bridge.message(bridge.READY, NONCE), frame[:10], error, frame[10:],
                                        bridge.message(bridge.BYE)]})
                raised, emitted, closed = run_main(script)
                self.assertIsInstance(raised, ConnectionError)
                self.assertEqual(emitted, [input_event(packet)])
                self.assertEqual(closed, [UHID, PORT])

    def test_partial_writes_retry_the_same_bytes(self):
        packet = bytes([0x7e, 0x7f, 0x7d, 1]) * 16
        frame = bridge.message(bridge.REPORT, packet)
        hello = bridge.message(bridge.HELLO, NONCE)
        results = iter([len(hello), 5, BlockingIOError(errno.EAGAIN, "retry"),
                        InterruptedError(errno.EINTR, "retry"), len(frame) - 5])
        wire = bytearray()
        attempts = []

        def write(fd, data):
            self.assertEqual(fd, PORT)
            attempts.append(bytes(data))
            result = next(results)
            if isinstance(result, BaseException):
                raise result
            wire.extend(data[:result])
            return result

        script = Script([([UHID], []), ([], [PORT]), ([PORT], [])] + [([], [PORT])] * 4 + [([PORT], [])],
                        {UHID: [output_event(packet)],
                         PORT: [bridge.message(bridge.READY, NONCE), bridge.message(bridge.BYE)]}, write)
        raised, _, closed = run_main(script)
        self.assertIsInstance(raised, ConnectionError)
        self.assertEqual(attempts, [hello, frame] + [frame[5:]] * 3)
        self.assertEqual(bytes(wire), hello + frame)
        self.assertEqual(closed, [UHID, PORT])

    def test_persistent_temporary_errors_do_not_renew_the_lease(self):
        for operation in ("read", "write"):
            with self.subTest(operation=operation):
                now = [0]
                state = {"active": False}

                def read(fd, _):
                    if fd == UHID:
                        return output_event(bytes(64))
                    if not state["active"]:
                        state["active"] = True
                        return bridge.message(bridge.READY, NONCE)
                    raise BlockingIOError(errno.EAGAIN, "retry")

                def write(_, data):
                    if not state["active"] or operation == "read":
                        return len(data)
                    raise BlockingIOError(errno.EAGAIN, "retry")

                class Clocked(Script):
                    def wait(self, readable, writable, *_):
                        now[0] += 1
                        if now[0] > 20:
                            raise AssertionError("no lease")
                        if now[0] == 1:
                            return [UHID], [], []
                        return [PORT] if operation == "read" or now[0] == 2 else [], writable, []

                script = Clocked([], {})
                script.read = read
                script.write = write
                raised, _, closed = run_main(script, clock=lambda: now[0])
                self.assertIsInstance(raised, ConnectionError)
                self.assertIn("lease", str(raised))
                self.assertEqual(now[0], 12)
                self.assertEqual(closed, [UHID, PORT])

    def test_terminal_port_errors_close_the_device(self):
        for terminal in ("eof", "malformed", "broken-pipe", "zero-write"):
            with self.subTest(terminal=terminal):
                def write(_, data):
                    if terminal == "broken-pipe" and not data.startswith(bridge.message(bridge.HELLO, NONCE)):
                        raise BrokenPipeError(errno.EPIPE, "closed")
                    if terminal == "zero-write" and not data.startswith(bridge.message(bridge.HELLO, NONCE)):
                        return 0
                    return len(data)

                steps = [([UHID], []), ([], [PORT])]
                steps += ([([PORT], []), ([], [PORT])] if terminal in ("broken-pipe", "zero-write")
                          else [([PORT], []), ([PORT], [])])
                script = Script(steps,
                                {UHID: [output_event(bytes(64))],
                                 PORT: [bridge.message(bridge.READY, NONCE),
                                        b"\x7ebad\x7f" if terminal == "malformed" else b""]}, write)
                raised, _, closed = run_main(script)
                self.assertIsInstance(raised, ValueError if terminal == "malformed" else OSError)
                self.assertEqual(closed, [UHID, PORT])


class FIDOShutdown(unittest.TestCase):
    """A stop never completes or corrupts a frame half written: nothing is
    added to the wire on the way out."""

    def stopped_stream(self, cut, *, stop="interrupt"):
        packet = bytes([1, 2, 3, 4, 0x90, 0, 200]) + bytes(range(57))
        hello = bridge.message(bridge.HELLO, NONCE)
        wire = bytearray()
        writes = [0]

        def write(fd, data):
            self.assertEqual(fd, PORT)
            writes[0] += 1
            if writes[0] == 3 and stop == "broken-pipe":
                raise BrokenPipeError(errno.EPIPE, "Synthetic transport failure")
            count = cut if writes[0] == 2 else len(data)
            wire.extend(bytes(data[:count]))
            if writes[0] == 2 and stop == "during-write":
                raise KeyboardInterrupt("Stop after the transport accepted bytes")
            return count

        steps = [([UHID], []), ([], [PORT]), ([PORT], []), ([], [PORT])]
        if stop == "broken-pipe":
            steps += [([], [PORT])]
        elif stop == "backpressure":
            steps += [([UHID], [])] * 300
        script = Script(steps, {UHID: [output_event(packet)] * 301,
                                PORT: [bridge.message(bridge.READY, NONCE)]}, write)
        raised, _, closed = run_main(script)
        self.assertEqual(closed, [UHID, PORT])
        self.assertEqual(bytes(wire[:len(hello)]), hello)
        return bytes(wire), packet, raised

    def assert_safe_stream(self, wire, packet, cut):
        reader = bridge.FrameReader()
        frames = reader.feed(wire)
        reports = [payload for kind, payload in frames if kind == bridge.REPORT]
        frame = bridge.message(bridge.REPORT, packet)
        self.assertEqual(reports, [packet] if cut == len(frame) else [])
        self.assertEqual(wire, bridge.message(bridge.HELLO, NONCE) + frame[:cut])
        if cut in (0, len(frame)):
            reader.finish()
        else:
            with self.assertRaises(ConnectionError):
                reader.finish()

    def test_service_stop_cannot_complete_or_corrupt_a_partial_report(self):
        for cut in range(75):
            with self.subTest(cut=cut):
                wire, packet, raised = self.stopped_stream(cut)
                # A write that takes nothing is the channel gone.
                self.assertIsInstance(raised, ConnectionError if cut == 0 else KeyboardInterrupt)
                self.assert_safe_stream(wire, packet, cut)

    def test_signal_after_transport_accepts_bytes_cannot_corrupt_a_report(self):
        for cut in (0, 1, 8, 64, 73, 74):
            with self.subTest(cut=cut):
                wire, packet, raised = self.stopped_stream(cut, stop="during-write")
                self.assertIsInstance(raised, KeyboardInterrupt)
                self.assert_safe_stream(wire, packet, cut)

    def test_failed_writes_and_backpressure_cannot_append_bytes_on_cleanup(self):
        for stop, failure in (("broken-pipe", BrokenPipeError), ("backpressure", BufferError)):
            with self.subTest(stop=stop):
                wire, packet, raised = self.stopped_stream(64, stop=stop)
                self.assertIsInstance(raised, failure)
                self.assert_safe_stream(wire, packet, 64)

    def test_uhid_close_failure_still_closes_the_transport_without_writing(self):
        closed = []

        def close(fd):
            closed.append(fd)
            if fd == UHID:
                raise OSError("Synthetic UHID close failure")

        with patch.object(bridge.os, "geteuid", return_value=0), \
                patch.object(bridge.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=65534)), \
                patch.object(bridge.os, "open", side_effect=[PORT, UHID]), \
                patch.object(bridge, "create_device"), patch.object(bridge, "drop_privileges"), \
                patch.object(bridge, "wait_for_host"), \
                patch.object(bridge, "relay", side_effect=KeyboardInterrupt), \
                patch.object(bridge.os, "write") as write, patch.object(bridge.os, "close", side_effect=close):
            with self.assertRaises(OSError):
                bridge.main()
            write.assert_not_called()
        self.assertEqual(closed, [UHID, PORT])


if __name__ == "__main__":
    unittest.main()
