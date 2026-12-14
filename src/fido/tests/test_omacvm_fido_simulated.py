#!/usr/bin/env python3
# From try-omarchy (github.com/omacom/try-omarchy), MIT, (c) Try Omarchy contributors.
# Origin: guest/package/tests/test_fido_simulated.py (PR #406); the relay's
# event-order properties are new here.
"""The security key's VM side under generated input: frames split, joined and
broken at every byte, the shared wire vectors, UHID's reports, and the relay's
states under random orders of app, kernel, Mac and clock events (fixed seeds).
  python3 src/fido/tests/test_omacvm_fido_simulated.py"""
import itertools
import json
from pathlib import Path
import random
import struct
import unittest
from unittest.mock import call, patch

from test_omacvm_fido import NONCE, UHID, bridge, output_event, uhid_event


SEED = 0xF1D020261021
VECTORS = Path(__file__).resolve().parent / "fido-wire-vectors.json"


def generated_frames(generator, reports):
    return ([(bridge.HELLO, NONCE), (bridge.READY, NONCE), (bridge.PING, b"")]
            + [(bridge.REPORT, generator.randbytes(64)) for _ in range(reports)]
            + [(bridge.PONG, b""), (bridge.BYE, b"")])


class FIDOSimulatedFrames(unittest.TestCase):
    def test_restart_greeting_discards_every_partial_escaped_report(self):
        report = bytes((0x7d, 0x7e, 0x7f)[index % 3] for index in range(64))
        old = bridge.message(bridge.REPORT, report)
        greeting = bridge.message(bridge.HELLO, bytes(reversed(NONCE)))
        for cut in range(1, len(old)):
            for split in range(len(greeting) + 1):
                reader = bridge.FrameReader()
                self.assertEqual(reader.feed(old[:cut]), [])
                self.assertEqual(reader.feed(greeting[:split]) + reader.feed(greeting[split:]),
                                 [(bridge.HELLO, bytes(reversed(NONCE)))])
                reader.finish()

    def test_restart_markers_are_data_inside_every_hid_byte_range(self):
        for start in range(0, 256, 64):
            report = bytes(range(start, start + 64))
            wire = bridge.message(bridge.REPORT, report)
            for cut in range(len(wire) + 1):
                reader = bridge.FrameReader()
                self.assertEqual(reader.feed(wire[:cut]) + reader.feed(wire[cut:]), [(bridge.REPORT, report)])
                reader.finish()

    def test_independent_golden_vectors(self):
        vectors = json.loads(VECTORS.read_text())
        for vector in vectors:
            payload = bytes.fromhex(vector["payload_hex"])
            wire = bytes.fromhex(vector["wire_hex"])
            self.assertEqual(bridge.message(vector["kind"], payload), wire)
            reader = bridge.FrameReader()
            self.assertEqual(reader.feed(wire), [(vector["kind"], payload)])
            reader.finish()
        self.assertEqual(len(vectors), 13)

    def test_seeded_streams_survive_splits_coalescing_and_empty_reads(self):
        generator = random.Random(SEED)
        splits = chunks = 0
        for index in range(64):
            packets = generated_frames(generator, 1 + index % 8)
            wire = b"".join(bridge.message(*packet) for packet in packets)
            reader = bridge.FrameReader()
            self.assertEqual(reader.feed(wire), packets)
            reader.finish()
            if index < 16:
                for cut in range(len(wire) + 1):
                    reader = bridge.FrameReader()
                    self.assertEqual(reader.feed(wire[:cut]) + reader.feed(wire[cut:]), packets)
                    reader.finish()
                    splits += 1
            for _ in range(8):
                reader = bridge.FrameReader()
                result, offset = [], 0
                while offset < len(wire):
                    size = min(len(wire) - offset, generator.randrange(1, 98))
                    result.extend(reader.feed(wire[offset:offset + size]))
                    self.assertEqual(reader.feed(b""), [])
                    offset += size
                reader.finish()
                self.assertEqual(result, packets)
                chunks += 1
        self.assertGreater(splits, 5840)
        self.assertEqual(chunks, 512)

    def test_invalid_header_bytes_reject_without_advertised_payload(self):
        headers = []
        hello = bytearray(b"TOFD\x02\x01\0\x10")
        for offset in range(5):
            for value in range(256):
                if value != hello[offset]:
                    header = hello.copy()
                    header[offset] = value
                    headers.append(header)
        for kind in set(range(256)) - set(range(1, 7)):
            header = hello.copy()
            header[5] = kind
            headers.append(header)
        for kind in range(1, 7):
            expected = 16 if kind <= 2 else 64 if kind == 3 else 0
            original = bytearray(b"TOFD" + bytes([2, kind, 0, expected]))
            for value in range(256):
                for offset, valid in ((6, 0), (7, expected)):
                    if value != valid:
                        header = original.copy()
                        header[offset] = value
                        headers.append(header)
        for header in headers:
            with self.assertRaises(ValueError):
                bridge.FrameReader().feed(bridge.record(header))
        self.assertEqual(len(headers), 4585)

    def test_eof_and_read_limit_boundaries(self):
        packets = generated_frames(random.Random(SEED), 3)
        wire = b"".join(bridge.message(*packet) for packet in packets)
        complete, total = {0}, 0
        for packet in packets:
            total += len(bridge.message(*packet))
            complete.add(total)
        for cut in range(len(wire) + 1):
            reader = bridge.FrameReader()
            decoded = reader.feed(wire[:cut])
            accepted = b"".join(bridge.message(*packet) for packet in decoded)
            self.assertEqual(accepted, wire[:len(accepted)])
            if cut in complete:
                reader.finish()
            else:
                with self.assertRaises(ConnectionError):
                    reader.finish()
        reader = bridge.FrameReader()
        at_limit = bridge.message(bridge.PING) * 407 + bridge.message(bridge.HELLO, NONCE)
        self.assertEqual(reader.feed(at_limit), [(bridge.PING, b"")] * 407 + [(bridge.HELLO, NONCE)])
        reader.finish()
        with self.assertRaises(ValueError):
            reader.feed(at_limit + b"T")
        reader.finish()


class FIDOSimulatedUHID(unittest.TestCase):
    def test_fragmented_host_reports_reach_only_the_uhid_input_path(self):
        generator = random.Random(SEED)
        for count in range(1, 9):
            relay = bridge.Relay(clock=lambda: 0, nonce=lambda: NONCE)
            relay.uhid(output_event(bytes(64)))
            reports = [generator.randbytes(64) for _ in range(count)]
            wire = (bridge.message(bridge.READY, NONCE)
                    + b"".join(bridge.message(bridge.REPORT, report) for report in reports)
                    + bridge.message(bridge.PONG) + bridge.message(bridge.BYE))
            offset = 0
            with self.assertRaisesRegex(ConnectionError, "released"):
                while offset < len(wire):
                    size = min(len(wire) - offset, generator.randrange(1, 34))
                    relay.host(wire[offset:offset + size])
                    offset += size
            self.assertEqual(relay.events, [(12, struct.pack("<H", 64) + report) for report in reports])

    def test_uhid_normalizes_only_unnumbered_reports(self):
        generator = random.Random(SEED)
        for _ in range(64):
            report = generator.randbytes(64)
            self.assertEqual(bridge.output_report(output_event(report)), report)
            self.assertEqual(bridge.output_report(output_event(b"\0" + report)), report)
        report = bytes(range(64))
        for report_id in range(1, 256):
            with self.assertRaises(ValueError):
                bridge.output_report(output_event(bytes([report_id]) + report))
        for size in range(130):
            if size not in (64, 65):
                with self.assertRaises(ValueError):
                    bridge.output_report(output_event(bytes(size)))
        for report_type in (0, 2, 3, 255):
            event = output_event(report)[:-1] + bytes([report_type])
            with self.assertRaises(ValueError):
                bridge.output_report(event)

    def test_uhid_retry_preserves_whole_events_and_stops_at_its_deadline(self):
        event = struct.pack("<I", 12) + struct.pack("<H", 64) + bytes(range(64))
        cases = 0
        for count in range(1, 4):
            for errors in itertools.product((BlockingIOError, InterruptedError), repeat=count):
                with patch.object(bridge.time, "monotonic", return_value=0), \
                        patch.object(bridge.select, "select"), \
                        patch.object(bridge.os, "write", side_effect=[error() for error in errors] + [len(event)]) as write:
                    bridge.emit(UHID, 12, event[4:])
                    self.assertEqual(write.call_args_list, [call(UHID, event)] * (count + 1))
                cases += 1
        with patch.object(bridge.time, "monotonic", side_effect=[0, .5, 1, 2]), \
                patch.object(bridge.select, "select"), \
                patch.object(bridge.os, "write", side_effect=BlockingIOError()) as write:
            with self.assertRaises(TimeoutError):
                bridge.emit(UHID, 12, event[4:])
            self.assertEqual(write.call_args_list, [call(UHID, event)] * 3)
        self.assertEqual(cases, 14)


class Mac:
    """The Mac's side as the relay sees it: reads what the relay sent, answers
    a HELLO with READY or a refusal (or not at all), sends reports while it
    holds the key, and sometimes stale frames."""

    def __init__(self, generator):
        self.generator = generator
        self.reader = bridge.FrameReader()
        self.granted = set()
        self.session = False
        self.answers = []
        self.last_hello = None
        self.guest_bye_since_hello = False

    def drain(self, relay, test):
        wire = bytes(relay.outgoing)
        relay.outgoing.clear()
        sent = []
        for offset in range(0, len(wire), 4096):
            sent += self.reader.feed(wire[offset:offset + 4096])
        for kind, payload in sent:
            if kind == bridge.HELLO:
                self.last_hello = payload
                self.guest_bye_since_hello = False
                answer = self.generator.random()
                if answer < .7:
                    self.granted.add(payload)
                    self.session = True
                    self.answers.append(bridge.message(bridge.READY, payload))
                elif answer < .85:
                    self.session = False
                    self.answers.append(bridge.message(bridge.BYE))
            elif kind == bridge.REPORT:
                test.assertIn(self.last_hello, self.granted, "a report before READY")
                test.assertFalse(self.guest_bye_since_hello, "a report after the guest's BYE")
            elif kind == bridge.PING:
                if self.session:
                    self.answers.append(bridge.message(bridge.PONG))
            elif kind == bridge.BYE:
                self.guest_bye_since_hello = True
                self.session = False
            else:
                test.fail(f"the relay sent kind {kind}")

    def frame(self):
        if self.answers and self.generator.random() < .8:
            return self.answers.pop(0)
        choice = self.generator.randrange(5)
        if choice == 0:
            return bridge.message(bridge.READY, self.generator.randbytes(16))
        if choice == 1 and self.last_hello is not None:
            # A second READY to the last HELLO (a grant too).
            self.granted.add(self.last_hello)
            return bridge.message(bridge.READY, self.last_hello)
        if choice == 2:
            return bridge.message(bridge.REPORT, self.generator.randbytes(64))
        if choice == 3:
            return bridge.message(bridge.PONG)
        return bridge.message(bridge.BYE)


class FIDOSimulatedStates(unittest.TestCase):
    """Random orders of app writes, opens and closes, control requests, the
    Mac's frames and the clock. Properties:
      - no REPORT reaches the Mac before its READY to the current HELLO
      - the last close plus 1.5 s leaves the relay IDLE, the key let go,
        never by ending the process
      - a BYE while NEGOTIATING: IDLE with nothing held
      - a BYE while ACTIVE ends the relay (ConnectionError)
      - held reports stay within QUEUE_LIMIT
      - every GET_REPORT and SET_REPORT gets EIO, in every state"""

    SEQUENCES = 600
    STEPS = 80

    def test_event_orders(self):
        counts = {"sequences": 0, "steps": 0, "released": 0, "refused": 0, "ended": 0, "active": 0}
        for sequence in range(self.SEQUENCES):
            generator = random.Random(SEED + sequence)
            self.run_sequence(generator, counts)
            counts["sequences"] += 1
        self.assertEqual(counts["sequences"], self.SEQUENCES)
        for key in ("released", "refused", "ended", "active"):
            self.assertGreater(counts[key], 20, f"{key}: {counts}")

    def run_sequence(self, generator, counts):
        now = [0.0]
        relay = bridge.Relay(clock=lambda: now[0], nonce=lambda: generator.randbytes(16))
        mac = Mac(generator)
        closed_at = None
        last_host_frame = 0.0
        for _ in range(self.STEPS):
            counts["steps"] += 1
            before = relay.state
            relay.events.clear()
            action = generator.randrange(10)
            try:
                if action <= 1:
                    # Now and then a burst: a large CTAP message written at once.
                    for _ in range(300 if generator.random() < .03 else 1):
                        relay.uhid(output_event(generator.randbytes(64)))
                    closed_at = None
                elif action == 2:
                    kind = generator.choice((bridge.UHID_OPEN, bridge.UHID_CLOSE, bridge.UHID_START, bridge.UHID_STOP))
                    relay.uhid(uhid_event(kind))
                    if kind == bridge.UHID_OPEN:
                        closed_at = None
                    elif kind == bridge.UHID_CLOSE and before != bridge.IDLE:
                        closed_at = now[0]
                elif action == 3:
                    kind = generator.choice((bridge.UHID_GET_REPORT, bridge.UHID_SET_REPORT))
                    request = generator.randrange(1 << 32)
                    relay.uhid(uhid_event(kind, request))
                    reply = ((10, struct.pack("<IHH", request, 5, 0)) if kind == bridge.UHID_GET_REPORT
                             else (14, struct.pack("<IH", request, 5)))
                    self.assertEqual(relay.events, [reply])
                elif action <= 5:
                    mac.drain(relay, self)
                elif action <= 7:
                    frame = mac.frame()
                    kind = bridge.FrameReader().feed(frame)[0][0]
                    relay.host(frame)
                    last_host_frame = now[0]
                    if kind == bridge.BYE and before == bridge.NEGOTIATING:
                        self.assertEqual((relay.state, bytes(relay.pending)), (bridge.IDLE, b""))
                        counts["refused"] += 1
                    if kind == bridge.BYE and before == bridge.ACTIVE:
                        self.fail("a BYE while ACTIVE must end the relay")
                    if kind == bridge.REPORT and before != bridge.ACTIVE:
                        self.assertEqual(relay.events, [])
                else:
                    now[0] += generator.choice((.05, .3, 1, 1.6, 3))
                    relay.tick()
                    if closed_at is not None and now[0] >= closed_at + bridge.IDLE_RELEASE:
                        self.assertEqual((relay.state, bytes(relay.pending)), (bridge.IDLE, b""))
                        if before != bridge.IDLE:
                            counts["released"] += 1
                        closed_at = None
            except ConnectionError as error:
                self.assertEqual(before, bridge.ACTIVE, error)
                if "lease expired" in str(error):
                    self.assertGreaterEqual(now[0] - last_host_frame, bridge.LEASE)
                    self.assertTrue(closed_at is None or now[0] < closed_at + bridge.IDLE_RELEASE)
                counts["ended"] += 1
                return
            except ValueError as error:
                # Only a READY while ACTIVE: the Mac sent a second one.
                self.assertEqual(before, bridge.ACTIVE, error)
                return
            if relay.state == bridge.ACTIVE:
                counts["active"] += 1
            if relay.state != bridge.NEGOTIATING:
                self.assertEqual(bytes(relay.pending), b"")
            self.assertLessEqual(len(relay.pending), bridge.QUEUE_LIMIT)
            if relay.state == bridge.IDLE:
                self.assertIsNone(relay.timeout())
        mac.drain(relay, self)



class FIDORandomBytes(unittest.TestCase):
    """Random bytes into every parser the Mac's side or the kernel feeds:
    nothing but the parsers' own errors, only whole frames, nothing grows."""

    def test_frame_reader_takes_any_bytes(self):
        generator = random.Random(SEED ^ 0xF022)
        frames = refused = 0
        for round_ in range(3000):
            reader = bridge.FrameReader()
            header = bytes([0x7E]) + b"TOFD\x02" + bytes([generator.randint(1, 6), 0, generator.choice((0, 16, 64))])
            stream = bytearray()
            while len(stream) < generator.randint(1, 600):
                pick = generator.randrange(6)
                stream += header if pick == 0 else bytes([generator.choice((0x7D, 0x7E, 0x7F))]) if pick == 1 \
                    else generator.randbytes(generator.randint(1, 40))
            offset = 0
            try:
                while offset < len(stream):
                    size = min(len(stream) - offset, generator.randint(1, 8 if round_ % 2 else 4096))
                    for kind, payload in reader.feed(bytes(stream[offset:offset + size])):
                        frames += 1
                        self.assertIn(kind, range(1, 7))
                        self.assertEqual(len(payload), 16 if kind in (bridge.HELLO, bridge.READY)
                                         else 64 if kind == bridge.REPORT else 0)
                    offset += size
                    self.assertLessEqual(len(reader.buffer), 8 + 64)
            except ValueError:
                refused += 1
        self.assertGreater(refused, 1000)

    def test_uhid_events_of_any_shape(self):
        generator = random.Random(SEED ^ 0x0E0E)
        relay = bridge.Relay(clock=lambda: 0.0, nonce=lambda: NONCE)
        refused = 0
        for _ in range(20000):
            kind = generator.choice((bridge.UHID_OUTPUT, bridge.UHID_OPEN, bridge.UHID_CLOSE, bridge.UHID_GET_REPORT,
                                     bridge.UHID_SET_REPORT, bridge.UHID_START, generator.randrange(1 << 32)))
            event = struct.pack("<I", kind) + generator.randbytes(generator.choice((0, 3, 4, 100, 4096, 4099, 4376)))
            try:
                relay.uhid(event)
            except (ValueError, OSError):
                refused += 1
            # What it queues stays bounded: one frame per output, pending within its limit.
            self.assertLessEqual(len(relay.pending), bridge.QUEUE_LIMIT)
            for kind_, payload in relay.events:
                self.assertIn(kind_, (bridge.UHID_GET_REPORT_REPLY, bridge.UHID_SET_REPORT_REPLY))
            relay.events.clear()
            relay.outgoing.clear()
        self.assertGreater(refused, 1000)


if __name__ == "__main__":
    unittest.main()
