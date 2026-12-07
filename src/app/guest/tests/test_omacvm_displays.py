#!/usr/bin/env python3
"""Tests for omacvm-displays' desktop check (no VM needed).

    python3 src/app/guest/tests/test_omacvm_displays.py
"""
import importlib.machinery
import importlib.util
import json
import os
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile
import zlib

HERE = pathlib.Path(__file__).resolve().parent
loader = importlib.machinery.SourceFileLoader("omacvm_displays", str(HERE.parent / "omacvm-displays"))
spec = importlib.util.spec_from_loader("omacvm_displays", loader)
od = importlib.util.module_from_spec(spec)
loader.exec_module(od)


def mon(name, x, y, w, h, scale=2.0, **extra):
    m = {"name": name, "x": x, "y": y, "width": w, "height": h, "scale": scale, "transform": 0}
    m.update(extra)
    return m


def layers(**per_output):
    """layers(Virtual_1=[(ns, x, y, w, h), ...]) -> j/layers shape."""
    out = {}
    for key, items in per_output.items():
        name = key.replace("_", "-")
        out[name] = {"levels": {"0": [{"address": "0x1", "x": x, "y": y, "w": w, "h": h,
                                       "namespace": ns, "pid": 1} for ns, x, y, w, h in items],
                                "1": [], "2": [], "3": []}}
    return out


# The user's 2.8.0 test: external 3840x2400 @2 (Virtual-1), MacBook 3456x2160 @2 left of it.
MONS = [mon("Virtual-1", 1728, 0, 3840, 2400), mon("Virtual-2", 0, 0, 3456, 2160),
        mon("NOTCH", 0, 0, 3456, 74)]


class MisplacedWallpapers(unittest.TestCase):
    def test_all_in_place(self):
        l = layers(Virtual_1=[("omarchy-background", 1728, 0, 1920, 1200)],
                   Virtual_2=[("omarchy-background", 0, 0, 1728, 1080)],
                   NOTCH=[("omarchy-background", 0, 0, 1728, 37)])
        self.assertEqual(od.misplaced_wallpapers(MONS, l), [])

    def test_left_behind_after_a_move(self):
        # Virtual-2 came up to the right of Virtual-1, then moved to the left.
        l = layers(Virtual_1=[("omarchy-background", 1728, 0, 1920, 1200)],
                   Virtual_2=[("omarchy-background", 3648, 0, 1728, 1080)])
        self.assertEqual(od.misplaced_wallpapers(MONS, l),
                         ["Virtual-2: wallpaper at 3648,0 1728x1080, display at 0,0 1728x1080"])

    def test_wrong_size(self):
        l = layers(Virtual_1=[("omarchy-background", 1728, 0, 1920, 1200)],
                   Virtual_2=[("omarchy-background", 0, 0, 1024, 768)])
        self.assertEqual(len(od.misplaced_wallpapers(MONS, l)), 1)

    def test_fractional_rounding_is_fine(self):
        mons = [mon("Virtual-1", 0, 0, 3024, 1964, scale=1.6)]  # 1890 x 1227.5
        l = layers(Virtual_1=[("omarchy-background", 0, 0, 1890, 1228)])
        self.assertEqual(od.misplaced_wallpapers(mons, l), [])

    def test_no_shell_no_report(self):
        l = layers(Virtual_1=[("omarchy-bar", 1728, 0, 1920, 26)], Virtual_2=[])
        self.assertEqual(od.misplaced_wallpapers(MONS, l), [])

    def test_missing_layer_is_left_alone(self):
        l = layers(Virtual_1=[("omarchy-background", 1728, 0, 1920, 1200)], Virtual_2=[])
        self.assertEqual(od.misplaced_wallpapers(MONS, l), [])

    def test_notch_and_mirrors_ignored(self):
        mons = MONS[:2] + [mon("NOTCH", 0, 0, 3456, 74), mon("Virtual-3", 0, 0, 3456, 2160, mirrorOf="Virtual-2")]
        l = layers(Virtual_1=[("omarchy-background", 1728, 0, 1920, 1200)],
                   Virtual_2=[("omarchy-background", 0, 0, 1728, 1080)],
                   Virtual_3=[("omarchy-background", 99, 99, 10, 10)],
                   NOTCH=[("omarchy-background", 500, 500, 1, 1)])
        self.assertEqual(od.misplaced_wallpapers(mons, l), [])

    def test_disabled_and_rotated(self):
        mons = [mon("Virtual-1", 0, 0, 2400, 3840, transform=1), mon("Virtual-2", 0, 0, 100, 100, disabled=True)]
        l = layers(Virtual_1=[("omarchy-background", 0, 0, 1920, 1200)],
                   Virtual_2=[("omarchy-background", 9, 9, 9, 9)])
        self.assertEqual(od.misplaced_wallpapers(mons, l), [])

    def test_garbage_input(self):
        for m, l in [(None, None), ([], {}), ("x", "y"), ([1, None], {"a": 1}),
                     (MONS, {"Virtual-2": {"levels": {"0": [None, 3]}}})]:
            self.assertEqual(od.misplaced_wallpapers(m, l), [])


def ppm(w, h, pixel):
    return b"P6\n%d %d\n255\n" % (w, h) + bytes(pixel) * (w * h)


def ws(**per_id):
    return [{"id": int(k[1:]), "windows": v} for k, v in per_id.items()]


def active(m, wid, special=0):
    m = dict(m)
    m["activeWorkspace"] = {"id": wid}
    m["specialWorkspace"] = {"id": special}
    return m


class DesktopOutputs(unittest.TestCase):
    L = layers(Virtual_1=[("omarchy-background", 1728, 0, 1920, 1200)],
               Virtual_2=[("omarchy-background", 0, 0, 1728, 1080)],
               NOTCH=[("omarchy-background", 0, 0, 1728, 37)])

    def test_empty_workspaces_with_wallpaper(self):
        mons = [active(MONS[0], 1), active(MONS[1], 11), active(MONS[2], -1337)]
        self.assertEqual(od.desktop_outputs(mons, ws(w1=0, w11=0), self.L), ["Virtual-1", "Virtual-2"])

    def test_windows_special_mirror_and_no_wallpaper_skipped(self):
        mons = [active(MONS[0], 1), active(MONS[1], 11, special=-98),
                active(mon("Virtual-3", 0, 0, 3456, 2160, mirrorOf="Virtual-2"), 12),
                active(mon("Virtual-4", 0, 0, 10, 10), 13)]
        l = dict(self.L, **layers(Virtual_3=[("omarchy-background", 0, 0, 1, 1)]))
        self.assertEqual(od.desktop_outputs(mons, ws(w1=2, w11=0, w12=0, w13=0), l), [])

    def test_garbage(self):
        for m, w, l in [(None, None, None), ([], [], {}), ([1, "x"], "y", {"a": 1}),
                        ([{"name": "Virtual-1", "activeWorkspace": 3}], [], self.L)]:
            self.assertEqual(od.desktop_outputs(m, w, l), [])

    # Hyprland 0.57's JSON (as hyprctl printed it on 0.57.0-2): an id only for a numbered workspace; a special or
    # named one has its name and address, and specialWorkspace is {"address": "", "type": "", "name": ""} with none.
    @staticmethod
    def active57(m, wid=None, name=None, special=""):
        m = dict(m)
        a = {"address": str(wid) if wid else name, "type": "normal", "name": str(wid) if wid else name}
        if wid:
            a["id"] = wid
        m["activeWorkspace"] = a
        m["specialWorkspace"] = {"address": special, "type": "special" if special else "", "name": special}
        return m

    @staticmethod
    def ws57(*spaces):
        out = []
        for key, windows in spaces:
            w = {"address": str(key), "type": "normal", "name": str(key), "windows": windows}
            if isinstance(key, int):
                w["id"] = key
            out.append(w)
        return out

    def test_057_empty_numbered_workspaces(self):
        mons = [self.active57(MONS[0], 1), self.active57(MONS[1], 11), self.active57(MONS[2], name="h057n")]
        self.assertEqual(od.desktop_outputs(mons, self.ws57((1, 0), (11, 0), ("h057n", 0)), self.L),
                         ["Virtual-1", "Virtual-2"])

    def test_057_scratchpad_shown_is_not_the_desktop(self):
        mons = [self.active57(MONS[0], 1, special="special:magic"), self.active57(MONS[1], 11)]
        self.assertEqual(od.desktop_outputs(mons, self.ws57((1, 0), (11, 0)), self.L), ["Virtual-2"])

    def test_057_named_workspace_by_its_name(self):
        mons = [self.active57(MONS[0], name="h057n"), self.active57(MONS[1], name="busy")]
        self.assertEqual(od.desktop_outputs(mons, self.ws57(("h057n", 0), ("busy", 2)), self.L), ["Virtual-1"])


class LayoutEvent(unittest.TestCase):
    def test_events(self):
        self.assertTrue(od.layout_event(b"monitoraddedv2>>2,Virtual-2,QEMU\n"))
        self.assertTrue(od.layout_event(b"workspace>>1\nmonitorremoved>>Virtual-2\n"))
        self.assertTrue(od.layout_event(b"configreloaded>>\n"))
        # grim (the desktop check's own screenshots) must not count as a layout change
        self.assertFalse(od.layout_event(b"screencast>>1,monitor\nscreencastv2>>1,monitor,Virtual-1\n"))
        self.assertFalse(od.layout_event(b"focusedmon>>Virtual-1,1\nfocusedmonv2>>Virtual-1,1\n"))


def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if pa <= pb and pa <= pc else b if pb <= pc else c


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


def png(rows, colour=6, depth=8, filters=(0,), interlace=0, extra=b"", idat_parts=1):
    """A PNG of rows (lists of pixel tuples, 16-bit samples for depth 16), written the
    textbook way; row y gets filter type filters[y % len(filters)]."""
    h, w = len(rows), len(rows[0])
    step = (3 if colour == 2 else 4) * depth // 8
    raw = b""
    prev = bytes(w * step)
    for y, row in enumerate(rows):
        line = bytes(v for px in row for s in px for v in ((s >> 8, s & 255) if depth == 16 else (s,)))
        kind = filters[y % len(filters)]
        out = bytearray([kind])
        for i, x in enumerate(line):
            a = line[i - step] if i >= step else 0
            b = prev[i]
            c = prev[i - step] if i >= step else 0
            out.append((x - (0, a, b, (a + b) // 2, paeth(a, b, c))[kind]) & 255)
        raw += bytes(out)
        prev = line
    data = zlib.compress(raw)
    cut = -(-len(data) // idat_parts)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, depth, colour, 0, 0, interlace))
            + extra + b"".join(chunk(b"IDAT", data[i:i + cut]) for i in range(0, len(data), cut))
            + chunk(b"IEND", b""))


def flat_png(w, h, pixel):
    return png([[pixel] * w] * h, colour=6 if len(pixel) == 4 else 2)


def picture(w, h, channels):
    return [[((x * 37) % 256, (y * 91) % 256, (x * y) % 256, (x + y) * 13 % 256)[:channels]
             for x in range(w)] for y in range(h)]


class PngPixels(unittest.TestCase):
    def test_every_filter_type(self):
        for channels, colour in ((4, 6), (3, 2)):
            rows = picture(7, 5, channels)
            want = bytes(v for row in rows for px in row for v in px)
            for filters in ((0,), (1,), (2,), (3,), (4,), (0, 1, 2, 3, 4)):
                self.assertEqual(od.png_pixels(png(rows, colour=colour, filters=filters)),
                                 (7, 5, channels, want), (colour, filters))

    def test_16_bit_gives_the_high_byte(self):
        rows = [[(0xAB12, 0x00FF, 0xFF00, 0x0101)] * 3, [(0x1234, 0xFFFF, 0, 0x8000)] * 3]
        for filters in ((0,), (4,), (1, 3)):
            self.assertEqual(od.png_pixels(png(rows, depth=16, filters=filters)),
                             (3, 2, 4, bytes((0xAB, 0, 0xFF, 1) * 3 + (0x12, 0xFF, 0, 0x80) * 3)))
        self.assertEqual(od.png_pixels(png([[(0x1100, 0x2200, 0x33FF)]], colour=2, depth=16)),
                         (1, 1, 3, bytes((0x11, 0x22, 0x33))))

    def test_other_chunks_and_split_data(self):
        rows = picture(9, 4, 4)
        data = png(rows, extra=chunk(b"tEXt", b"Software\0grim"), idat_parts=3)
        self.assertEqual(od.png_pixels(data)[3], bytes(v for row in rows for px in row for v in px))

    def test_refused(self):
        good = flat_png(4, 3, (1, 2, 3, 4))
        bad_crc = good[:-5] + bytes([good[-5] ^ 1]) + good[-4:]
        cases = {
            "empty": b"", "ppm": ppm(4, 3, (1, 2, 3)), "garbage": b"\x89PNG\r\n\x1a\nxyz",
            "bad crc": bad_crc,
            "palette": png([[(1, 2, 3)]], colour=3), "grey": png([[(1, 2, 3)]], colour=0),
            "grey alpha": png([[(1, 2, 3, 4)]], colour=4),
            "interlaced": png([[(1, 2, 3, 4)]], interlace=1),
        }
        for cut in (10, 30, len(good) - 13, len(good) - 1):
            cases[f"cut at {cut}"] = good[:cut]
        header = struct.pack(">IIBBBBB", 2048, 1024, 8, 6, 0, 0, 0)  # 2 M pixels: more than a grab
        cases["too big"] = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(b""))
                            + chunk(b"IEND", b""))
        short = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 3, 8, 6, 0, 0, 0))
        cases["rows missing"] = short + chunk(b"IDAT", zlib.compress(bytes(17 * 2))) + chunk(b"IEND", b"")
        cases["not zlib"] = short + chunk(b"IDAT", b"not zlib at all") + chunk(b"IEND", b"")
        cases["filter 5"] = (short + chunk(b"IDAT", zlib.compress(bytes([5]) + bytes(16) + bytes(17 * 2)))
                             + chunk(b"IEND", b""))
        cases["4-bit"] = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 1, 4, 2, 0, 0, 0))
                          + chunk(b"IDAT", zlib.compress(bytes(4))) + chunk(b"IEND", b""))
        cases["no width"] = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 0, 3, 8, 6, 0, 0, 0))
                             + chunk(b"IEND", b""))
        for name, data in cases.items():
            self.assertIsNone(od.png_pixels(data), name)
            self.assertIsNone(od.png_shown(data, od.HYPR_GREY), name)

    def test_more_data_than_the_picture_is_not_unpacked(self):
        raw = (bytes([0]) + bytes((9, 9, 9, 255)) * 4) * 3 + bytes(50 << 20)
        data = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 3, 8, 6, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
        self.assertEqual(od.png_pixels(data), (4, 3, 4, bytes((9, 9, 9, 255)) * 12))


class Shown(unittest.TestCase):
    G = od.HYPR_GREY

    def test_grey_is_undrawn(self):
        self.assertTrue(od.undrawn(od.png_shown(flat_png(40, 30, (17, 17, 17)), self.G)))
        self.assertTrue(od.undrawn(od.png_shown(flat_png(40, 30, (18, 16, 17, 255)), self.G)))

    def test_alpha_0_is_undrawn(self):
        # HDR: grim reads Hyprland's SDR copy, (0,0,0,0) where only the background colour is.
        self.assertTrue(od.undrawn(od.png_shown(flat_png(40, 30, (0, 0, 0, 0)), self.G)))
        self.assertTrue(od.undrawn(od.png_shown(flat_png(8, 8, (90, 4, 7, 0)), self.G)))

    def test_wallpaper_is_drawn(self):
        mixed = png([[(17, 17, 17, 255)] * 4] * 10 + [[(90, 140, 200, 255)] * 4] * 10)
        self.assertFalse(od.undrawn(od.png_shown(mixed, self.G)))
        half = png([[(0, 0, 0, 0)] * 4] * 10 + [[(90, 140, 200, 255)] * 4] * 10)
        self.assertFalse(od.undrawn(od.png_shown(half, self.G)))

    def test_flat_other_colour_is_not_undrawn(self):
        # A plain wallpaper, black too: drawn (alpha 255 in HDR's copy, no grey in SDR).
        for pixel in ((0, 0, 0), (0, 0, 0, 255), (40, 90, 200), (40, 90, 200, 255), (0, 0, 0, 128)):
            self.assertFalse(od.undrawn(od.png_shown(flat_png(8, 8, pixel), self.G)), pixel)

    def test_bar_rows_do_not_count(self):
        # A drawn bar at the top over a missing wallpaper is still undrawn.
        for empty in ((17, 17, 17, 255), (0, 0, 0, 0)):
            img = png([[(30, 30, 46, 255)] * 10] * 2 + [[empty] * 10] * 18)
            self.assertTrue(od.undrawn(od.png_shown(img, self.G)), empty)

    def test_another_background_colour(self):
        grey = od.background_colour({"int": 0xff202122})
        self.assertTrue(od.undrawn(od.png_shown(flat_png(8, 8, (0x20, 0x21, 0x22)), grey)))
        self.assertFalse(od.undrawn(od.png_shown(flat_png(8, 8, (17, 17, 17)), grey)))

    def test_not_a_png(self):
        for data in (b"", ppm(8, 8, (17, 17, 17)), b"garbage"):
            self.assertIsNone(od.png_shown(data, self.G))
            self.assertFalse(od.undrawn(od.png_shown(data, self.G)))

    def test_background_colour(self):
        self.assertEqual(od.background_colour({"int": 0xff202122}), (0x20, 0x21, 0x22))
        self.assertEqual(od.background_colour(None), od.HYPR_GREY)
        self.assertEqual(od.background_colour({"int": "x"}), od.HYPR_GREY)


class GrimLook(unittest.TestCase):
    """undrawn_outputs() with grim faked where it is run: each picture format grim is
    asked for (-t) gets that format of the same screen. Rows (hdr-grab, Hyprland 0.56.2
    and 0.57.0, HDR): where only the background colour is, grim gives (0,0,0) in PPM and
    alpha 0 in PNG (Hyprland's SDR copy for captures has nothing there), while the screen
    shows the grey; a drawn pixel, black too, has alpha 255; in SDR grim gives the grey."""

    def look(self, ppm_pixel, png_data, grim_rc=0):
        self.asked = []

        def run(argv, **kw):
            self.asked.append(argv)
            fmt = argv[argv.index("-t") + 1] if "-t" in argv else "png"
            out = ppm(40, 30, ppm_pixel) if fmt == "ppm" else png_data
            return od.subprocess.CompletedProcess(argv, grim_rc, stdout=out, stderr=b"")
        hypr = {"j/monitors": [active(mon("Virtual-1", 0, 0, 1920, 1080), 1)],
                "j/workspaces": ws(w1=0),
                "j/layers": layers(Virtual_1=[("omarchy-background", 0, 0, 1920, 1080)]),
                "j/getoption misc:background_color": {"int": 0xff111111}}
        with mock.patch.object(od, "hypr_json", hypr.get), mock.patch.object(od.subprocess, "run", run), \
                mock.patch.object(od, "log") as log:
            out = od.undrawn_outputs()
        self.logged = [c.args[0] for c in log.call_args_list]
        return out

    def test_hdr_nothing_drawn_is_seen(self):
        self.assertEqual(self.look((0, 0, 0), flat_png(40, 30, (0, 0, 0, 0))), ["Virtual-1"])

    def test_hdr_black_wallpaper_is_drawn(self):
        self.assertEqual(self.look((0, 0, 0), flat_png(40, 30, (0, 0, 0, 255))), [])

    def test_hdr_wallpaper_is_drawn(self):
        self.assertEqual(self.look((127, 50, 118), flat_png(40, 30, (127, 50, 118, 255))), [])

    def test_sdr_grey_is_seen(self):
        self.assertEqual(self.look((17, 17, 17), flat_png(40, 30, (17, 17, 17))), ["Virtual-1"])

    def test_grim_is_asked_for_a_small_png(self):
        self.look((17, 17, 17), flat_png(4, 4, (17, 17, 17)))
        self.assertEqual(self.asked, [["grim", "-s", "0.1", "-o", "Virtual-1", "-t", "png", "-"]])

    def test_an_unreadable_grab_is_not_counted_and_said_once(self):
        od.grab_unread_said = False
        self.addCleanup(setattr, od, "grab_unread_said", False)
        self.assertEqual(self.look((17, 17, 17), b"\x89PNG not really"), [])
        self.assertEqual(len(self.logged), 1)
        self.assertIn("Virtual-1", self.logged[0])
        self.assertEqual(self.look((17, 17, 17), b"", grim_rc=1), [])
        self.assertEqual(self.logged, [])


class Agent(unittest.TestCase):
    """check_desktop: look when due, confirm, restart once, rate-limited, counted on success."""

    def make(self, problems, locked=False, exit_code=0):
        self.problems = problems
        self.locked = locked
        self.exit_code = exit_code
        a = od.Agent.__new__(od.Agent)
        a.looks = []
        a.shell = None
        a.suspect = None
        a.repairs = 0
        a.attempts = 0
        a.repaired_at = -od.REPAIR_EVERY
        a.repair = None
        a.repairing = []
        a.repaired_for = []
        a.said = []
        self.started = []
        self.clock = [1000.0]
        test = self

        class P:
            def __init__(self, argv, **kw):
                test.started.append(argv)
                self.returncode = None

            def poll(self):
                self.returncode = test.exit_code
                return self.returncode
        for target, value in [("undrawn_outputs", lambda: list(self.problems)),
                              ("misplaced_wallpapers", lambda m, l: []),
                              ("hypr_json", lambda c: None),
                              ("screen_locked", lambda: self.locked),
                              ("config_flag", lambda n: True),
                              ("REPAIRS", pathlib.Path("/nonexistent/omacvm-test/shell-repairs"))]:
            patcher = mock.patch.object(od, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        for patcher in (mock.patch.object(od.time, "monotonic", lambda: self.clock[0]),
                        mock.patch.object(od.subprocess, "Popen", P)):
            patcher.start()
            self.addCleanup(patcher.stop)
        return a

    def run_for(self, a, seconds, step=1.0):
        end = self.clock[0] + seconds
        while self.clock[0] < end:
            self.clock[0] += step
            a.check_desktop()
            a.repair_done()

    def test_nothing_due_nothing_done(self):
        a = self.make(["Virtual-2"])
        self.run_for(a, 300)
        self.assertEqual(self.started, [])

    def test_confirm_then_restart_once(self):
        a = self.make(["Virtual-2"])
        a.look_in(10)
        self.run_for(a, 12)                       # first sight only
        self.assertEqual(self.started, [])
        self.run_for(a, 6)                        # confirmed 4 s later
        self.assertEqual(self.started, [["omarchy-restart-shell"]])
        self.assertEqual(a.repairs, 1)

    def test_drawn_again_resets(self):
        a = self.make(["Virtual-2"])
        a.look_in(1)
        self.run_for(a, 2)
        self.problems = []
        self.run_for(a, 10)
        self.problems = ["Virtual-2"]
        a.look_in(1)
        self.run_for(a, 2)                        # a new first sight
        self.assertEqual(self.started, [])

    def test_new_shell_is_looked_at(self):
        a = self.make([])
        with mock.patch.object(od, "shell_pid", lambda: 4242):
            a.watch_shell()
        self.assertEqual(len(a.looks), len(od.SHELL_LOOKS))
        with mock.patch.object(od, "shell_pid", lambda: 4242):
            a.watch_shell()                       # same shell: no new looks
        self.assertEqual(len(a.looks), len(od.SHELL_LOOKS))

    def test_layout_burst_one_look(self):
        a = self.make([])
        for _ in range(10):
            self.clock[0] += 0.2
            a.layout_changed()
        self.assertEqual(len(a.looks), 1)

    def test_locked_waits_and_does_not_count(self):
        a = self.make(["Virtual-2"], locked=True)
        a.look_in(1)
        self.run_for(a, 60)
        self.assertEqual(self.started, [])
        self.assertEqual(a.repairs, 0)
        self.locked = False                       # unlocked: the pending look restarts it
        self.run_for(a, 40)
        self.assertEqual(self.started, [["omarchy-restart-shell"]])

    def test_failed_restart_not_counted_but_rate_limited(self):
        a = self.make(["Virtual-2"], exit_code=1)
        a.look_in(1)
        self.run_for(a, 10)
        self.assertEqual(len(self.started), 1)
        self.assertEqual(a.repairs, 0)
        self.assertEqual(a.repaired_for, [])
        for _ in range(20):                       # failing restarts: every 2 min, then stop
            a.look_in(1)
            self.run_for(a, 30)
        self.assertLessEqual(len(self.started), 2 * od.REPAIR_MAX)
        self.assertGreater(len(self.started), 1)

    def test_dpms_off_not_judged(self):
        mons = [dict(active(MONS[0], 1), dpmsStatus=False), dict(active(MONS[1], 11), dpmsStatus=True)]
        self.assertEqual(od.desktop_outputs(mons, ws(w1=0, w11=0), DesktopOutputs.L), ["Virtual-2"])

    def test_same_after_restart_stops(self):
        a = self.make(["Virtual-2"])
        for _ in range(10):
            a.look_in(1)
            self.run_for(a, od.REPAIR_EVERY)
        self.assertEqual(len(self.started), 1)

    def test_good_look_after_repair_allows_another(self):
        a = self.make(["Virtual-2"])
        a.look_in(1)
        self.run_for(a, 10)
        self.assertEqual(len(self.started), 1)    # repaired once
        self.problems = []
        a.look_in(1)
        self.run_for(a, 10)                       # the new shell draws
        self.problems = ["Virtual-2"]             # later the same output goes grey again
        for _ in range(2):                        # (once the 2-minute gap is over)
            a.look_in(1)
            self.run_for(a, od.REPAIR_EVERY)
        self.assertEqual(len(self.started), 2)
        self.assertEqual(a.repairs, 2)

    def test_at_most_three(self):
        a = self.make(["Virtual-2"])
        for i in range(20):
            self.problems = [f"Virtual-{2 + i % 2}"]  # a different display each time
            a.look_in(1)
            self.run_for(a, od.REPAIR_EVERY)
        self.assertEqual(len(self.started), od.REPAIR_MAX)

    def test_switched_off(self):
        a = self.make(["Virtual-2"])
        with mock.patch.object(od, "config_flag", lambda n: n != "repair-shell"):
            for _ in range(5):
                a.look_in(1)
                self.run_for(a, od.REPAIR_EVERY)
        self.assertEqual(self.started, [])


MOVE = "misc:mouse_move_enables_dpms"
KEY = "misc:key_press_enables_dpms"


class FakeVideoHypr:
    """Hyprland 0.56.2's j/clients, j/monitors and j/getprop ... idle_inhibit for the
    video check: inhibitingIdle is true for an app's own zwp_idle_inhibit AND for
    windows with an idle_inhibit rule (Omarchy's full-screen and noidle rules)."""

    def __init__(self):
        self.clients = []
        self.monitors = [{"name": "Virtual-1", "id": 0, "activeWorkspace": {"id": 1, "name": "1"},
                          "specialWorkspace": {"id": 0, "name": ""}, "dpmsStatus": True, "disabled": False}]
        self.rules = {}           # address -> idle_inhibit mode (0 none, 1 always, 2 focus, 3 fullscreen)
        self.asked = []
        self.down = False         # Hyprland does not answer

    def window(self, address, pid=100, ws=1, inhibiting=True, **extra):
        c = {"address": address, "pid": pid, "workspace": {"id": ws, "name": str(ws)},
             "inhibitingIdle": inhibiting, "hidden": False, "mapped": True, "fullscreen": 0}
        c.update(extra)
        self.clients.append(c)
        return c

    def json(self, command):
        self.asked.append(command)
        if self.down:
            return None
        if command == "j/clients":
            return self.clients
        if command == "j/monitors":
            return self.monitors
        if command.startswith("j/getprop address:") and command.endswith(" idle_inhibit"):
            return {"idle_inhibit": self.rules.get(command.split(":", 1)[1].split()[0], 0)}
        return None


class VideoOutputs(unittest.TestCase):
    """Which outputs show a video (the Mac keeps its display on for them): no false positives."""

    def setUp(self):
        self.h = FakeVideoHypr()
        self.locked = False
        self.exe = {100: "/usr/bin/mpv"}
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.proc = self.tmp / "proc"
        self.local = self.tmp / "pacman-local"
        self.local.mkdir()
        self.chromium_dir = self.tmp / "usr/lib/chromium"
        self.chromium_dir.mkdir(parents=True)
        (self.chromium_dir / "icudtl.dat").write_bytes(b"")
        self.electron_dir = self.tmp / "usr/lib/electron39"
        self.electron_dir.mkdir(parents=True)
        (self.electron_dir / "icudtl.dat").write_bytes(b"")
        self.firefox_dir = self.tmp / "usr/lib/firefox"
        self.firefox_dir.mkdir(parents=True)
        (self.firefox_dir / "libxul.so").write_bytes(b"")
        self.firefox = str(self.firefox_dir / "firefox")
        self.logged = []
        for target, value in [("hypr_json", self.h.json), ("screen_locked", lambda: self.locked),
                              ("CHROMIUM_EXE", str(self.chromium_dir / "chromium")),
                              ("PACMAN_LOCAL", self.local), ("log", self.logged.append)]:
            patcher = mock.patch.object(od, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        od._chromium_cache.clear()
        od._gecko_cache.clear()
        self.start = {}
        self.locks = od.DisplayLocks(proc=self.proc)

    def fake_proc(self):
        """A fake /proc from self.exe, with each process's start time (self.start)."""
        for p, exe in self.exe.items():
            d = self.proc / str(p)
            d.mkdir(parents=True, exist_ok=True)
            link = d / "exe"
            if link.is_symlink():
                link.unlink()
            link.symlink_to(exe)
            (d / "stat").write_text(f"{p} (a (b) c) S " + "0 " * 18 + f"{self.start.get(p, 4242)} 0 0\n")

    def counts(self, pid):
        """player_counts against the fake /proc."""
        self.fake_proc()
        return od.player_counts(pid, proc=self.proc, local=self.local, locks=self.locks)

    def outputs(self, counted=None):
        self.fake_proc()
        return od.inhibiting_outputs(self.h.json("j/clients"), self.h.json("j/monitors"),
                                     od.idle_rule_free, od.screen_locked, counts=self.counts,
                                     asks=self.locks.gecko_holds, counted=counted)

    def chromium(self, version):
        for d in self.local.iterdir():
            d.rmdir()
        (self.local / f"chromium-{version}").mkdir()
        od._chromium_cache.clear()

    def test_mpv_playing_counts(self):
        self.h.window("0xaaab1b61d100")
        self.assertEqual(self.outputs(), ["Virtual-1"])

    def test_nothing_inhibits_nothing_more_asked(self):
        self.h.window("0x1", inhibiting=False)
        self.assertEqual(od.video_outputs(), [])
        self.assertEqual(self.h.asked, ["j/clients"])   # idle: one request per look

    def test_paused_video_does_not_count(self):
        # mpv and browsers drop their inhibitor while paused: inhibitingIdle false.
        self.h.window("0x1", inhibiting=False)
        self.assertEqual(self.outputs(), [])

    def test_window_rules_do_not_count(self):
        # A full-screen terminal (Omarchy's fullscreen rule), a noidle-tagged window: Hyprland's rule, not the app.
        for address, mode in (("0x1", 3), ("0x2", 1), ("0x3", 2)):
            self.h.window(address)
            self.h.rules[address] = mode
        self.assertEqual(self.outputs(), [])
        self.assertTrue(all(c.startswith("j/getprop") for c in self.h.asked[2:]))

    def test_an_odd_getprop_answer_does_not_count(self):
        self.h.window("0x1")
        for answer in (None, {}, {"idle_inhibit": "0"}, {"idle_inhibit": False}, [0]):
            with mock.patch.object(od, "hypr_json", lambda c, a=answer: a if "getprop" in c else self.h.json(c)):
                self.assertEqual(self.outputs(), [], answer)

    def test_other_workspace_does_not_count(self):
        self.h.window("0x1", ws=2)
        self.assertEqual(self.outputs(), [])

    def test_hidden_special_workspace_does_not_count_shown_one_does(self):
        self.h.window("0x1", ws=-98)
        self.assertEqual(self.outputs(), [])
        self.h.monitors[0]["specialWorkspace"] = {"id": -98, "name": "special:scratchpad"}
        self.assertEqual(self.outputs(), ["Virtual-1"])

    def test_output_off_or_disabled_does_not_count(self):
        self.h.window("0x1")
        self.h.monitors[0]["dpmsStatus"] = False
        self.assertEqual(self.outputs(), [])
        self.h.monitors[0]["dpmsStatus"] = True
        self.h.monitors[0]["disabled"] = True
        self.assertEqual(self.outputs(), [])

    def test_not_a_mac_output_does_not_count(self):
        self.h.window("0x1")
        self.h.monitors[0]["name"] = "NOTCH"
        self.assertEqual(self.outputs(), [])

    def test_hidden_or_unmapped_window_does_not_count(self):
        self.h.window("0x1", hidden=True)
        self.h.window("0x2", mapped=False)
        self.assertEqual(self.outputs(), [])

    def test_covered_by_another_full_screen_window(self):
        self.h.window("0x1")
        self.h.window("0x2", inhibiting=False, fullscreen=1, pid=200)
        self.assertEqual(self.outputs(), [])

    def test_the_video_itself_full_screen_counts(self):
        self.h.window("0x1", fullscreen=1)
        self.assertEqual(self.outputs(), ["Virtual-1"])

    def test_locked_session_does_not_count(self):
        self.h.window("0x1")
        self.locked = True
        self.assertEqual(self.outputs(), [])

    def test_lock_asked_only_when_something_counts(self):
        asked = []
        self.h.window("0x1", ws=2)
        od.inhibiting_outputs(self.h.clients, self.h.monitors, od.idle_rule_free,
                              lambda: asked.append(1) or False, counts=self.counts)
        self.assertEqual(asked, [])

    def test_two_outputs(self):
        self.h.monitors.append({"name": "Virtual-2", "activeWorkspace": {"id": 5}, "specialWorkspace": {"id": 0},
                                "dpmsStatus": True})
        self.h.window("0x1", ws=5)
        self.assertEqual(self.outputs(), ["Virtual-2"])
        self.h.window("0x2", ws=1)
        self.assertEqual(self.outputs(), ["Virtual-1", "Virtual-2"])

    def test_chromium_before_157_does_not_count(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.h.window("0x1")
        self.chromium("156.0.7500.1-1")
        self.assertEqual(self.outputs(), [])
        self.chromium("153.0.8010.36-1")
        self.assertEqual(self.outputs(), [])

    def test_chromium_157_counts(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.h.window("0x1")
        self.chromium("157.0.7600.10-1")
        self.assertEqual(self.outputs(), ["Virtual-1"])

    def test_chromium_replaced_while_it_runs_does_not_count(self):
        self.exe[100] = str(self.chromium_dir / "chromium") + " (deleted)"
        self.h.window("0x1")
        self.chromium("157.0.7600.10-1")
        self.assertEqual(self.outputs(), [])

    def test_chromium_unknown_version_does_not_count(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.h.window("0x1")
        self.assertEqual(self.outputs(), [])   # no chromium package in the database

    def test_electron_and_other_chromium_builds_do_not_count(self):
        self.chromium("160.0.1-1")
        self.exe[100] = str(self.electron_dir / "electron")
        self.h.window("0x1")
        self.assertEqual(self.outputs(), [])

    # Chromium 156 and older: the kind of its wake lock, told to org.freedesktop.ScreenSaver (DisplayLocks).

    def display_lock(self, pid=100, sender=":1.49"):
        self.fake_proc()
        return self.locks.inhibit(sender, pid)

    def test_chromium_156_counts_with_a_display_lock(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.chromium("156.0.8078.79-1")
        self.h.window("0x1")
        self.assertEqual(self.outputs(), [])              # music, a download, a call: Wayland only
        self.assertIsInstance(self.display_lock(), int)
        self.assertEqual(self.outputs(), ["Virtual-1"])   # "Video Wake Lock", told over D-Bus

    def test_chromium_display_lock_without_wayland_inhibit_does_not_count(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.chromium("156.0.8078.79-1")
        self.h.window("0x1", inhibiting=False)
        self.display_lock()
        self.assertEqual(self.outputs(), [])              # Hyprland says which window, and that it is seen

    def test_chromium_display_lock_on_a_hidden_workspace_does_not_count(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.h.window("0x1", ws=3)
        self.display_lock()
        self.assertEqual(self.outputs(), [])

    def test_chromium_display_lock_released(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.chromium("156.0.8078.79-1")
        self.h.window("0x1")
        cookie = self.display_lock()
        self.locks.uninhibit(":1.7", cookie)              # another caller cannot release it
        self.assertEqual(self.outputs(), ["Virtual-1"])
        self.locks.uninhibit(":1.49", cookie)             # paused, or the tab went to the background
        self.assertEqual(self.outputs(), [])

    def test_chromium_gone_from_the_bus_lets_go(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.h.window("0x1")
        self.display_lock()
        self.locks.gone(":1.49")                          # quit or crashed without UnInhibit
        self.assertEqual(self.outputs(), [])

    def test_a_pid_used_again_does_not_count(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.h.window("0x1")
        self.display_lock()
        self.start[100] = 9999                            # Chromium died, another process got its pid
        self.assertEqual(self.outputs(), [])
        self.assertEqual(self.locks.count(), 0)

    def test_electron_with_a_display_lock_counts(self):
        self.exe[100] = str(self.electron_dir / "electron")
        self.h.window("0x1")
        self.assertEqual(self.outputs(), [])
        self.display_lock()
        self.assertEqual(self.outputs(), ["Virtual-1"])

    def test_only_chromium_and_gecko_based_callers_get_a_lock(self):
        self.exe[100] = "/usr/bin/mpv"
        self.exe[101] = str(self.tmp / "opt/firefox/firefox")   # no libxul.so beside it: not Gecko
        self.exe[103] = "/usr/bin/python3.14"
        self.assertIsNone(self.display_lock(100))
        self.assertIsNone(self.display_lock(101))
        self.assertIsNone(self.display_lock(102))         # no such process
        self.assertIsNone(self.display_lock(103))
        for pid in (0, -1, True, "100", None):
            self.assertIsNone(self.locks.inhibit(":1.9", pid), pid)
        self.assertIsNone(self.locks.inhibit(None, 100))
        self.assertEqual(self.locks.count(), 0)
        self.exe[104] = self.firefox
        self.assertIsInstance(self.display_lock(104), int)
        self.assertEqual(self.locks.count(), 1)

    def test_display_locks_are_capped(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        cookies = {self.display_lock() for _ in range(od.DISPLAY_LOCKS_MAX)}
        self.assertEqual(len(cookies), od.DISPLAY_LOCKS_MAX)
        self.assertIsNone(self.display_lock())

    def test_screensaver_answers(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        self.exe[101] = self.firefox
        self.exe[102] = "/usr/bin/mpv"
        self.fake_proc()
        kind, cookie = od.screensaver_answer(self.locks, "Inhibit", ":1.49",
                                             ("/usr/lib/chromium/chromium", "Video Wake Lock"), 100)
        self.assertEqual(kind, "cookie")
        self.assertTrue(self.locks.holds(100))
        # Firefox gets a cookie for every reason; the reason says whether it counts
        self.assertEqual(od.screensaver_answer(self.locks, "Inhibit", ":1.50", ("Firefox", "Playing audio"), 101)[0],
                         "cookie")
        self.assertFalse(self.locks.gecko_holds(101))
        self.assertEqual(od.screensaver_answer(self.locks, "Inhibit", ":1.50", ("Firefox", "Playing video"), 101)[0],
                         "cookie")
        self.assertTrue(self.locks.gecko_holds(101))
        self.assertEqual(od.screensaver_answer(self.locks, "Inhibit", ":1.50", ("Firefox",), 101)[0], "cookie")
        # SDL, mpv and the rest get an error, so they fall back as when nobody serves the name
        self.assertEqual(od.screensaver_answer(self.locks, "Inhibit", ":1.52", ("mpv", "Playing video"), 102),
                         ("error", "org.freedesktop.DBus.Error.NotSupported",
                          "only Chromium's and Firefox's wake locks"))
        self.assertEqual(od.screensaver_answer(self.locks, "Inhibit", ":1.51", ("x", "y"), None)[0], "error")
        self.assertEqual(od.screensaver_answer(self.locks, "UnInhibit", ":1.49", (cookie,), None), ("done", None))
        self.assertFalse(self.locks.holds(100))
        self.assertEqual(od.screensaver_answer(self.locks, "UnInhibit", ":1.49", ("x",), None), ("done", None))
        self.assertEqual(od.screensaver_answer(self.locks, "GetActive", ":1.49", (), 100)[0], "error")

    # Firefox: every wake lock goes to org.freedesktop.ScreenSaver with its reason, never to Wayland.

    def gecko_lock(self, reason="Playing video", pid=100, sender=":1.60"):
        self.exe[pid] = self.firefox
        self.fake_proc()
        return self.locks.inhibit(sender, pid, reason)

    def test_firefox_video_counts_without_a_wayland_inhibit(self):
        self.h.window("0x1", inhibiting=False)
        self.exe[100] = self.firefox
        self.assertEqual(self.outputs(), [])                 # no lock: nothing
        self.assertIsInstance(self.gecko_lock(), int)
        counted = set()
        self.assertEqual(self.outputs(counted), ["Virtual-1"])
        self.assertEqual(counted, {100})
        self.assertTrue(self.locks.gecko_holds(100))

    def test_firefox_screen_wake_lock_counts(self):
        self.h.window("0x1", inhibiting=False)
        self.gecko_lock("Screen lock")
        self.assertEqual(self.outputs(), ["Virtual-1"])

    def test_firefox_other_reasons_get_a_cookie_and_never_count(self):
        self.h.window("0x1", inhibiting=False)
        for reason in ("Playing audio", "Autoscroll", "Download in progress", "Video abspielen", "", None, 5,
                       "playing video", "Playing video "):
            self.assertIsInstance(self.gecko_lock(reason), int, reason)
            self.assertEqual(self.outputs(), [], reason)
            self.assertFalse(self.locks.gecko_holds(100))
            self.assertFalse(self.locks.holds(100))
        self.assertEqual(self.locks.count(), 9)
        self.assertEqual(self.locks.gecko_pids(), set())

    def langpack(self, lang, text, when):
        """A language pack installed with this Firefox (browser/extensions), as pacman's firefox-i18n-*."""
        ext = self.firefox_dir / "browser/extensions"
        ext.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(ext / f"langpack-{lang}@firefox.mozilla.org.xpi", "w") as z:
            z.writestr("manifest.json", "{}")
            z.writestr(f"chrome/{lang}/locale/{lang}/global/dom/dom.properties", text)
        os.utime(ext, (when, when))

    def test_a_language_packs_names_count(self):
        # Firefox 158 with firefox-i18n-de and its interface in German sent "Video abspielen" (row R16).
        self.langpack("de", "# comment\nWakeLockVideoPlaying = Video abspielen\nWakeLockAudioPlaying = Audiowiedergabe\n"
                            "WakeLockScreenLock = Sperrbildschirm\nWakeLockAutoscroll = Automatisches Scrollen\n", 1000)
        self.h.window("0x1", inhibiting=False)
        for reason in ("Video abspielen", "Sperrbildschirm", "Playing video"):
            cookie = self.gecko_lock(reason)
            self.assertEqual(self.outputs(), ["Virtual-1"], reason)
            self.locks.uninhibit(":1.60", cookie)
        for reason in ("Audiowiedergabe", "Automatisches Scrollen", "Playing audio"):
            self.gecko_lock(reason)
            self.assertEqual(self.outputs(), [], reason)
        self.assertEqual(self.logged, [])                    # known names: nothing to explain
        self.gecko_lock("Lecture vid\u00e9o")
        self.assertEqual(len(self.logged), 1)                # a language pack not installed with it

    def test_a_language_pack_added_later_is_read(self):
        self.langpack("de", "WakeLockVideoPlaying=Video abspielen\n", 1000)
        self.assertEqual(od.gecko_reasons(self.firefox)[0], {"Playing video", "Screen lock", "Video abspielen"})
        self.langpack("fr", "WakeLockVideoPlaying = Lecture vid\\u00e9o\n", 2000)   # an escape, as .properties allow
        self.assertIn("Lecture vid\u00e9o", od.gecko_reasons(self.firefox)[0])

    def test_a_broken_language_pack_is_ignored(self):
        ext = self.firefox_dir / "browser/extensions"
        ext.mkdir(parents=True)
        (ext / "langpack-xx@firefox.mozilla.org.xpi").write_bytes(b"not a zip")
        self.langpack("de", "WakeLockVideoPlaying\n=\nWakeLockScreenLock =\n", 3000)   # no names in it
        self.assertEqual(od.gecko_reasons(self.firefox), (frozenset(od.GECKO_DISPLAY_REASONS),
                                                          frozenset(od.GECKO_OTHER_REASONS)))
        self.h.window("0x1", inhibiting=False)
        self.gecko_lock()
        self.assertEqual(self.outputs(), ["Virtual-1"])

    def test_an_unknown_firefox_reason_is_logged_once(self):
        for _ in range(3):
            self.gecko_lock("Video abspielen")
            self.gecko_lock("Playing audio")
            self.gecko_lock("Playing video")
        self.assertEqual(len(self.logged), 1)
        self.assertIn("'Video abspielen'", self.logged[0])
        for n in range(20):
            self.gecko_lock(f"x{n}")
        self.assertEqual(len(self.logged), 8)               # at most 8 different ones

    def test_firefox_lock_released(self):
        self.h.window("0x1", inhibiting=False)
        cookie = self.gecko_lock()
        self.locks.uninhibit(":1.7", cookie)                # another caller cannot release it
        self.assertEqual(self.outputs(), ["Virtual-1"])
        self.locks.uninhibit(":1.60", cookie)               # paused, ended, the window hidden
        self.assertEqual(self.outputs(), [])
        self.gecko_lock()
        self.locks.gone(":1.60")                            # quit or killed: its name leaves the bus
        self.assertEqual(self.outputs(), [])
        self.gecko_lock()
        self.start[100] = 9999                              # another process got its pid
        self.assertEqual(self.outputs(), [])
        self.assertEqual(self.locks.count(), 0)

    def test_firefox_lock_where_it_cannot_be_seen_does_not_count(self):
        self.gecko_lock()
        cases = [dict(ws=2), dict(hidden=True), dict(mapped=False)]
        for extra in cases:
            self.h.clients = []
            self.h.window("0x1", inhibiting=False, **extra)
            self.assertEqual(self.outputs(), [], extra)
        self.h.clients = []
        self.h.window("0x1", inhibiting=False)
        self.h.window("0x2", inhibiting=False, fullscreen=1, pid=200)   # Omarchy's screensaver, say
        self.assertEqual(self.outputs(), [])
        self.h.clients = []
        self.h.window("0x1", inhibiting=False)
        self.h.rules["0x1"] = 1                             # a window rule says no idle: not a video
        self.assertEqual(self.outputs(), [])
        self.h.rules = {}
        self.h.monitors[0]["dpmsStatus"] = False
        self.assertEqual(self.outputs(), [])
        self.h.monitors[0]["dpmsStatus"] = True
        self.locked = True
        counted = set()
        self.assertEqual(self.outputs(counted), [])
        self.assertEqual(counted, set())
        self.locked = False
        self.h.window("0x3", inhibiting=False, fullscreen=1)            # the video itself full screen
        self.h.clients = [self.h.clients[-1]]
        self.assertEqual(self.outputs(), ["Virtual-1"])

    def test_firefox_with_a_wayland_inhibit_counts_as_before(self):
        self.exe[100] = self.firefox
        self.h.window("0x1")                                # MOZ_WAKE_LOCK_TYPE, or nobody serves the name
        counted = set()
        self.assertEqual(self.outputs(counted), ["Virtual-1"])
        self.assertEqual(self.locks.gecko_pids() & counted, set())   # no guest hold for it

    def test_another_process_with_a_firefox_lock_does_not_count(self):
        self.gecko_lock(pid=101)
        self.h.window("0x1", inhibiting=False, pid=100)
        self.assertEqual(self.outputs(), [])

    def test_full_locks_firefox_still_gets_a_cookie(self):
        self.exe[100] = str(self.chromium_dir / "chromium")
        for _ in range(od.DISPLAY_LOCKS_MAX):
            self.display_lock()
        self.assertIsNone(self.display_lock())                # Chromium: an error
        for reason in ("Playing video", "Playing audio", ""):
            cookie = self.gecko_lock(reason, pid=101)
            self.assertIsInstance(cookie, int, reason)        # Firefox: never an error
            self.locks.uninhibit(":1.60", cookie)
        self.assertFalse(self.locks.gecko_holds(101))         # not kept, never counts
        self.assertEqual(self.locks.count(), od.DISPLAY_LOCKS_MAX)
        self.assertEqual(len({self.gecko_lock(pid=101) for _ in range(3)}), 3)

    def test_video_outputs_asks_for_a_firefox_lock(self):
        self.h.window("0x1", inhibiting=False)
        self.assertEqual(od.video_outputs(locks=self.locks), [])
        self.assertEqual(self.h.asked, ["j/clients"])         # nothing asks: one request
        self.gecko_lock()
        counted = set()
        real = od.player_counts
        with mock.patch.object(od, "player_counts",
                               lambda pid, locks: real(pid, proc=self.proc, local=self.local, locks=locks)):
            self.assertEqual(od.video_outputs(counted, locks=self.locks), ["Virtual-1"])
        self.assertEqual(counted, {100})
        self.assertIn("j/monitors", self.h.asked)

    def test_proc_start(self):
        self.exe[100] = "/usr/bin/mpv"
        self.start[100] = 777
        self.fake_proc()
        self.assertEqual(od.proc_start(100, self.proc), "777")   # a name with ")" and spaces in it
        self.assertIsNone(od.proc_start(5, self.proc))

    def test_unknown_process_does_not_count(self):
        self.h.window("0x1", pid=999)
        self.h.window("0x2", pid=0)
        self.h.window("0x3", pid="100")
        self.assertEqual(self.outputs(), [])

    def test_garbage_from_hyprland(self):
        for clients, monitors in ((None, []), ([], None), ("x", []), ([1, None, "x", {"inhibitingIdle": True}], []),
                                  ([{"inhibitingIdle": True, "address": "0x1", "pid": 100, "workspace": 1}],
                                   self.h.monitors),
                                  ([{"inhibitingIdle": True, "address": "rm -rf", "pid": 100,
                                     "workspace": {"id": 1}}], self.h.monitors),
                                  ([{"inhibitingIdle": 1, "address": "0x1", "pid": 100, "workspace": {"id": 1}}],
                                   self.h.monitors),
                                  ([], [{"name": "Virtual-1", "activeWorkspace": {"id": True}}])):
            self.assertEqual(od.inhibiting_outputs(clients, monitors, od.idle_rule_free, lambda: False,
                                                   counts=self.counts), [], (clients, monitors))

    def test_no_answer_from_hyprland_is_none(self):
        self.h.down = True
        self.assertIsNone(od.video_outputs())


def _gio():
    try:
        from gi.repository import Gio, GLib
        return Gio, GLib
    except ImportError:
        return None


@unittest.skipUnless(shutil.which("dbus-daemon") and _gio(), "needs dbus-daemon and python-gobject (as in the VM)")
class ScreenSaverOnTheBus(unittest.TestCase):
    """serve_display_locks on a private bus: a Chromium-based caller gets a cookie and
    gives it back, a caller that leaves the bus loses it, anyone else gets an error."""

    def test_the_service(self):
        import os
        import subprocess
        import threading
        import time
        Gio, GLib = _gio()
        tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        (tmp / "chromium").mkdir()
        (tmp / "chromium/icudtl.dat").write_bytes(b"")
        me = tmp / "proc" / str(os.getpid())
        me.mkdir(parents=True)
        (me / "stat").write_text(f"{os.getpid()} (python3) S " + "0 " * 18 + "4242 0 0\n")

        def caller_is(exe):
            if (me / "exe").is_symlink():
                (me / "exe").unlink()
            (me / "exe").symlink_to(exe)

        daemon = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--nopidfile", "--print-address=1"],
                                  stdout=subprocess.PIPE, text=True)
        self.addCleanup(daemon.kill)
        address = daemon.stdout.readline().strip()
        locks = od.DisplayLocks(proc=tmp / "proc")
        with mock.patch.dict(os.environ, {"DBUS_SESSION_BUS_ADDRESS": address}), mock.patch.object(od, "log"):
            threading.Thread(target=od.serve_display_locks, args=(locks,), daemon=True).start()

            def connect():
                return Gio.DBusConnection.new_for_address_sync(
                    address, Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT |
                    Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)

            def call(conn, method, args, reply):
                return conn.call_sync(od.SCREENSAVER, od.SCREENSAVER_PATHS[0], od.SCREENSAVER, method, args,
                                      GLib.VariantType(reply), Gio.DBusCallFlags.NONE, 3000, None)

            conn = connect()
            for _ in range(50):
                owned = conn.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                       "NameHasOwner", GLib.Variant("(s)", (od.SCREENSAVER,)),
                                       GLib.VariantType("(b)"), Gio.DBusCallFlags.NONE, 3000, None).unpack()[0]
                if owned:
                    break
                time.sleep(0.1)
            self.assertTrue(owned)

            caller_is(str(tmp / "chromium/chromium"))
            (cookie,) = call(conn, "Inhibit", GLib.Variant("(ss)", ("chromium", "Video Wake Lock")), "(u)").unpack()
            self.assertTrue(locks.holds(os.getpid()))
            call(conn, "UnInhibit", GLib.Variant("(u)", (cookie,)), "()")
            self.assertFalse(locks.holds(os.getpid()))

            other = connect()
            call(other, "Inhibit", GLib.Variant("(ss)", ("chromium", "Video Wake Lock")), "(u)")
            self.assertTrue(locks.holds(os.getpid()))
            other.close_sync(None)                     # quit without UnInhibit
            for _ in range(50):
                if not locks.holds(os.getpid()):
                    break
                time.sleep(0.1)
            self.assertFalse(locks.holds(os.getpid()))

            (tmp / "firefox").mkdir()
            (tmp / "firefox/libxul.so").write_bytes(b"")
            caller_is(str(tmp / "firefox/firefox"))
            (cookie,) = call(conn, "Inhibit", GLib.Variant("(ss)", ("Firefox", "Playing video")), "(u)").unpack()
            self.assertTrue(locks.gecko_holds(os.getpid()))
            call(conn, "UnInhibit", GLib.Variant("(u)", (cookie,)), "()")
            self.assertFalse(locks.gecko_holds(os.getpid()))
            call(conn, "Inhibit", GLib.Variant("(ss)", ("Firefox", "Playing audio")), "(u)")   # a cookie, not counted
            self.assertFalse(locks.gecko_holds(os.getpid()))
            ff = connect()
            call(ff, "Inhibit", GLib.Variant("(ss)", ("Firefox", "Playing video")), "(u)")
            self.assertTrue(locks.gecko_holds(os.getpid()))
            ff.close_sync(None)                        # Firefox quit or was killed
            for _ in range(50):
                if not locks.gecko_holds(os.getpid()):
                    break
                time.sleep(0.1)
            self.assertFalse(locks.gecko_holds(os.getpid()))
            conn.close_sync(None)
            conn = connect()
            for _ in range(50):
                if locks.count() == 0:
                    break
                time.sleep(0.1)

            caller_is("/usr/bin/mpv")
            with self.assertRaises(GLib.Error) as refused:
                call(conn, "Inhibit", GLib.Variant("(ss)", ("mpv", "Playing video")), "(u)")
            self.assertIn("NotSupported", refused.exception.message)
            self.assertEqual(locks.count(), 0)

            # The bus goes away (the session ends, dbus restarts): the agent goes on.
            # Gio's shared bus SIGTERMs its process on close unless told not to.
            daemon.kill()
            daemon.wait()
            time.sleep(1.0)
            self.assertEqual(locks.count(), 0)   # still here


class VideoToTheMac(unittest.TestCase):
    """The agent's {"inhibit": [...]} lines: at once on a change, every 10 s while a video plays, [] once."""

    def make(self):
        a = od.Agent.__new__(od.Agent)
        a.outbox = b""
        a.inhibit = []
        a.last_inhibit = 0.0
        a.locks = od.DisplayLocks(proc=pathlib.Path("/nonexistent"))
        self.held = []
        a.awake = mock.Mock(want=self.held.append, release=lambda: self.held.append("released"))
        self.sent = []
        a.flush = lambda: None
        self.clock = [1000.0]
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        for patcher in (mock.patch.object(od.time, "monotonic", lambda: self.clock[0]),
                        mock.patch.object(od.time, "time", lambda: self.clock[0]),
                        mock.patch.object(od, "INHIBIT_STATE", self.tmp / "omacvm/video-outputs"),
                        mock.patch.object(od, "log", lambda m: None)):
            patcher.start()
            self.addCleanup(patcher.stop)
        return a

    def lines(self, a):
        return [json.loads(l) for l in a.outbox.split(b"\n") if l]

    def test_change_refresh_end(self):
        a = self.make()
        a.check_inhibit(lambda _c: [])
        self.assertEqual(a.outbox, b"")                    # nothing plays: nothing said
        a.check_inhibit(lambda _c: ["Virtual-1"])
        self.assertEqual(self.lines(a), [{"inhibit": ["Virtual-1"]}])
        a.outbox = b""
        a.check_inhibit(lambda _c: ["Virtual-1"])              # the refresh (the Mac's lease)
        self.assertEqual(self.lines(a), [{"inhibit": ["Virtual-1"]}])
        a.outbox = b""
        a.check_inhibit(lambda _c: [])
        self.assertEqual(self.lines(a), [{"inhibit": []}])  # [] once
        a.outbox = b""
        a.check_inhibit(lambda _c: [])
        self.assertEqual(a.outbox, b"")

    def test_status_shows_what_the_agent_counts(self):
        # `omacvm-displays status` runs in its own process: it cannot see the agent's
        # Chromium display locks, so it shows the agent's last list while that is fresh.
        a = self.make()
        with mock.patch.object(od, "video_outputs", lambda: ["Virtual-9"]):
            self.assertEqual(od.status_inhibit(), ["Virtual-9"])     # no agent: the Wayland view
            a.check_inhibit(lambda _c: ["Virtual-1"])
            self.assertEqual(od.status_inhibit(), ["Virtual-1"])
            self.clock[0] += 10
            a.check_inhibit(lambda _c: ["Virtual-1"])                    # refreshed while it plays
            self.clock[0] += 20
            self.assertEqual(od.status_inhibit(), ["Virtual-1"])
            a.check_inhibit(lambda _c: [])
            self.assertEqual(od.status_inhibit(), [])
            self.clock[0] += 31
            self.assertEqual(od.status_inhibit(), ["Virtual-9"])     # stale (the agent stopped looking)
            a.check_inhibit(lambda _c: ["Virtual-1"])
            with self.assertRaises(SystemExit):
                a.stop()
            self.assertEqual(od.status_inhibit(), ["Virtual-9"])     # the agent stopped
            od.INHIBIT_STATE.write_text("garbage")
            self.assertEqual(od.status_inhibit(), ["Virtual-9"])

    def test_no_answer_sends_nothing(self):
        a = self.make()
        a.check_inhibit(lambda _c: ["Virtual-1"])
        a.outbox = b""
        a.check_inhibit(lambda _c: None)                       # Hyprland gone: the Mac's lease runs out
        self.assertEqual(a.outbox, b"")
        self.assertEqual(a.inhibit, ["Virtual-1"])

    def test_only_the_newest_list_waits(self):
        a = self.make()
        a.outbox = b'{"monitors":[]}\n'
        a.check_inhibit(lambda _c: ["Virtual-1"])
        a.check_inhibit(lambda _c: ["Virtual-1"])
        a.check_inhibit(lambda _c: ["Virtual-1", "Virtual-2"])
        self.assertEqual(self.lines(a), [{"monitors": []}, {"inhibit": ["Virtual-1", "Virtual-2"]}])
        # A line half written stays whole.
        a.outbox = b'hibit":["Virtual-1"]}\n'
        a.check_inhibit(lambda _c: [])
        self.assertEqual(a.outbox, b'hibit":["Virtual-1"]}\n{"inhibit":[]}\n')

    def test_asked_every_10_s_with_the_report(self):
        a = self.make()
        asked = []
        a.check_inhibit = lambda: asked.append(self.clock[0])
        a.reported = None
        a.lua_changed = lambda: None
        with mock.patch.object(od, "monitors", lambda: None):
            for _ in range(60):          # the report every 0.5 s while following a change
                a.report()
                a.last_inhibit = asked[-1] if asked else a.last_inhibit
                self.clock[0] += 0.5
        # 30 s of reports every 0.5 s: about every 10 s, not every report.
        self.assertEqual(len(asked), 4)
        self.assertTrue(all(b - a >= od.INHIBIT_EVERY - 0.5 for a, b in zip(asked, asked[1:])))

    def test_stop_says_no_video(self):
        a = self.make()
        a.check_inhibit(lambda _c: ["Virtual-1"])
        with self.assertRaises(SystemExit):
            a.stop()
        self.assertEqual(self.lines(a)[-1], {"inhibit": []})
        b = self.make()
        with self.assertRaises(SystemExit):
            b.stop()
        self.assertEqual(b.outbox, b"")   # nothing played: nothing said

    def test_stay_awake_and_no_idle_lock_are_never_sent(self):
        src = (HERE.parent / "omacvm-displays").read_text()
        self.assertNotIn("stay-awake", src)
        self.assertNotIn("no-idle-lock", src.split('"""', 2)[2])   # only the docstring names it
        self.assertEqual(src.count('self.send({"inhibit": outputs})'), 1)


class FakeChild:
    """A started omacvm-awake (subprocess.Popen's part GuestAwake uses)."""

    def __init__(self, pid):
        self.pid = pid
        self.returncode = None
        self.stopped = False

    def poll(self):
        return self.returncode

    def terminate(self):
        self.stopped = True
        self.returncode = -15

    def wait(self, timeout=None):
        return self.returncode

    def kill(self):
        self.returncode = -9


class GuestAwakeTest(unittest.TestCase):
    """Omarchy's own idle held for a Firefox video: a child Quickshell while it
    counts, a 25 s lease renewed at each check, stopped when it ends, a limit on
    failed starts."""

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.path = self.tmp / "omacvm/guest-awake"
        self.clock = [100.0]
        self.children = []
        self.layers = {}
        self.logged = []
        patcher = mock.patch.object(od, "log", self.logged.append)
        patcher.start()
        self.addCleanup(patcher.stop)

    def start(self):
        child = FakeChild(500 + len(self.children))
        self.children.append(child)
        return child

    def make(self, start=None):
        return od.GuestAwake(path=self.path, qml=self.tmp / "omacvm-awake.qml", start=start or self.start,
                             layers=lambda: self.layers, clock=lambda: self.clock[0],
                             qs_runtime=self.tmp / "quickshell")

    def instance(self, pid, name):
        """Quickshell's folder for an instance: by-id/<name> (log, lock), by-pid/<pid> linking to it."""
        qs = self.tmp / "quickshell"
        folder = qs / "by-id" / name
        folder.mkdir(parents=True)
        (folder / "log.qslog").write_text("x")
        (qs / "by-pid").mkdir(exist_ok=True)
        (qs / "by-pid" / str(pid)).symlink_to(folder)
        return folder

    def show(self, child, namespace=od.AWAKE_NAMESPACE):
        self.layers = {"Virtual-1": {"levels": {"0": [], "2": [{"namespace": "omarchy-bar", "pid": 7},
                                                                 {"namespace": namespace, "pid": child.pid}]}}}

    def until(self):
        return json.loads(self.path.read_text())["until"]

    def test_hold_renew_release(self):
        a = self.make()
        a.want(True)
        self.assertEqual(len(self.children), 1)
        self.assertAlmostEqual(self.until(), od.time.time() + od.AWAKE_LEASE, delta=2)
        self.show(self.children[0])
        self.clock[0] += 10
        a.want(True)
        self.assertEqual(len(self.logged), 1)                       # holding, said once
        self.clock[0] += 10
        a.want(True)
        self.assertEqual(len(self.children), 1)                     # one child, the lease renewed
        self.assertEqual(len(self.logged), 1)
        a.want(False)
        self.assertFalse(self.path.exists())
        self.assertTrue(self.children[0].stopped)
        self.assertEqual(len(self.logged), 2)
        a.want(False)
        self.assertEqual(len(self.logged), 2)

    def test_never_without_a_firefox_video(self):
        a = self.make()
        for _ in range(3):
            a.want(False)
        self.assertEqual(self.children, [])
        self.assertFalse(self.path.exists())

    def test_a_leftover_lease_is_removed_at_start(self):
        self.path.parent.mkdir(parents=True)
        self.path.write_text('{"until": 9999999999}')
        self.make()
        self.assertFalse(self.path.exists())

    def test_a_child_that_ends_is_started_again(self):
        a = self.make()
        a.want(True)
        self.show(self.children[0])
        a.want(True)
        self.children[0].returncode = 1                             # Quickshell crashed
        self.clock[0] += 10
        a.want(True)
        self.assertEqual(len(self.children), 2)
        self.assertTrue(self.path.exists())

    def test_a_child_that_held_and_ended_never_uses_up_the_tries(self):
        a = self.make()
        rounds = od.AWAKE_TRIES + 3
        for n in range(1, rounds + 1):
            a.want(True)                                            # (re)started
            self.assertEqual(len(self.children), n)
            self.show(self.children[-1])
            self.clock[0] += 10
            a.want(True)                                            # held
            self.children[-1].returncode = 0                        # quit by itself: a stale lease, killed by hand
            self.clock[0] += 10
        a.want(True)
        self.assertEqual(len(self.children), rounds + 1)
        self.assertTrue(self.path.exists())
        self.assertFalse(any("not tried again" in l for l in self.logged))

    def test_failed_starts_count_in_a_row_only(self):
        a = self.make()
        a.want(True)
        self.children[-1].returncode = 1                            # failed before it showed
        a.want(True)
        self.children[-1].returncode = 1
        a.want(True)                                                # 2 failures in a row
        self.show(self.children[-1])
        a.want(True)                                                # this one shows: the count is cleared
        for _ in range(od.AWAKE_TRIES - 1):
            self.children[-1].returncode = 1
            a.want(True)
        self.assertFalse(any("not tried again" in l for l in self.logged))
        self.children[-1].returncode = 1
        a.want(True)                                                # AWAKE_TRIES in a row now
        self.assertIn("not tried again", self.logged[-1])

    def test_the_childs_quickshell_folder_goes_with_it(self):
        omarchy = self.instance(1101, "omarchyshell")                # Omarchy's own shell: never touched
        a = self.make()
        a.want(True)
        mine = self.instance(self.children[0].pid, "awake1")
        self.show(self.children[0])
        a.want(True)
        a.want(False)                                               # no Firefox video: stopped
        self.assertFalse(mine.exists())
        self.assertFalse((self.tmp / "quickshell/by-pid" / str(self.children[0].pid)).is_symlink())
        a.want(True)                                                # a new child that ends by itself
        mine = self.instance(self.children[1].pid, "awake2")
        self.children[1].returncode = 0
        a.want(True)
        self.assertFalse(mine.exists())
        self.assertTrue(omarchy.exists())
        self.assertTrue((self.tmp / "quickshell/by-pid/1101").is_symlink())

    def test_a_folder_outside_by_id_is_never_removed(self):
        outside = self.tmp / "elsewhere"
        outside.mkdir()
        a = self.make()
        a.want(True)
        (self.tmp / "quickshell/by-pid").mkdir(parents=True)
        (self.tmp / "quickshell/by-pid" / str(self.children[0].pid)).symlink_to(outside)
        a.want(False)
        self.assertTrue(outside.exists())
        a.want(True)                                                # no folder at all: nothing happens
        a.want(False)
        self.assertEqual(len(self.children), 2)

    def test_no_surface_counts_as_a_failure_and_three_stop_it(self):
        a = self.make()
        for n in range(1, od.AWAKE_TRIES + 1):
            a.want(True)
            self.assertEqual(len(self.children), n)
            self.clock[0] += od.AWAKE_SETTLE - 1
            a.want(True)
            self.assertFalse(self.children[-1].stopped)             # still has time
            self.clock[0] += 2
            a.want(True)                                            # an old Quickshell: no IdleInhibitor
            self.assertTrue(self.children[-1].stopped)
        self.assertFalse(self.path.exists())
        self.assertIn("not tried again", self.logged[-1])
        for _ in range(5):
            self.clock[0] += 10
            a.want(True)
        self.assertEqual(len(self.children), od.AWAKE_TRIES)        # given up for this agent
        self.assertFalse(self.path.exists())
        self.assertEqual(sum("not tried again" in l for l in self.logged), 1)

    def test_another_programs_surface_is_not_ours(self):
        a = self.make()
        a.want(True)
        self.layers = {"Virtual-1": {"levels": {"2": [{"namespace": od.AWAKE_NAMESPACE, "pid": 1}]}}}
        for garbage in (None, [], {"x": 1}, {"Virtual-1": {"levels": [1]}}, {"Virtual-1": {"levels": {"0": "x"}}}):
            self.layers = garbage
            a.want(True)
        self.assertEqual(self.logged, [])

    def test_no_quickshell(self):
        def missing():
            raise FileNotFoundError(2, "No such file or directory")
        a = self.make(start=missing)
        for _ in range(od.AWAKE_TRIES + 2):
            a.want(True)
        self.assertEqual(sum("not tried again" in l for l in self.logged), 1)
        self.assertFalse(self.path.exists())

    def test_the_agent_holds_only_for_a_firefox_window(self):
        a = od.Agent.__new__(od.Agent)
        a.outbox = b""
        a.inhibit = []
        a.last_inhibit = 0.0
        a.flush = lambda: None
        a.locks = mock.Mock(gecko_pids=lambda: {100})
        wants = []
        a.awake = mock.Mock(want=wants.append, release=lambda: wants.append("released"))
        with mock.patch.object(od, "INHIBIT_STATE", self.tmp / "video-outputs"):
            a.check_inhibit(lambda c: c.add(100) or ["Virtual-1"])        # Firefox's window counted
            a.check_inhibit(lambda c: c.add(200) or ["Virtual-1"])        # Chromium's or mpv's
            a.check_inhibit(lambda c: [])
            a.check_inhibit(lambda c: c.add(100) or None)                 # no answer: nothing changes
            with self.assertRaises(SystemExit):
                a.stop()
        self.assertEqual(wants, [True, False, False, "released"])

    def test_the_qml(self):
        qml = (HERE.parent / "omacvm-awake.qml").read_text()
        self.assertIn(f'WlrLayershell.namespace: "{od.AWAKE_NAMESPACE}"', qml)
        self.assertIn("mask: Region {}", qml)                      # takes no input
        self.assertIn("exclusionMode: ExclusionMode.Ignore", qml)  # reserves no space
        self.assertIn("WlrLayershell.layer: WlrLayer.Top", qml)
        self.assertIn('color: "transparent"', qml)
        # Made once after the surface maps, never switched (Hyprland 0.56 rechecks only when it is made or goes)
        self.assertRegex(qml, r"IdleInhibitor \{\s*window: surface\s*enabled: root\.armed\s*\}")
        self.assertRegex(qml, r"interval: 2000\s*running: surface\.backingWindowVisible\s*onTriggered: root\.armed = true")
        self.assertEqual(qml.count("armed = "), 1)
        self.assertIn('"/omacvm/guest-awake"', qml)
        self.assertEqual(od.AWAKE.name, "guest-awake")
        self.assertIn("if (until <= Date.now() / 1000)\n      Qt.quit()", qml)   # a stale lease: it goes
        self.assertIn("onLoadFailed: Qt.quit()", qml)
        install = (HERE.parent / "install.sh").read_text()
        self.assertIn(f"install -Dm644 omacvm-awake.qml {od.AWAKE_QML}", install)
        self.assertLess(install.index("omacvm-awake.qml"), install.index("restart omacvm-displays.service"))


class FakeHypr:
    """Hyprland's outputs with their DPMS, for Pause, and its two wake options
    (Omarchy turns both on): as Hyprland 0.56.2, a pointer move (or a key) with
    the option on turns EVERY output on while one is off."""

    def __init__(self, *names, off=(), config=None):
        self.dpms = {n: n not in off for n in names}
        self.calls = []
        self.refuse = False
        self.config = dict(config if config is not None else {MOVE: True, KEY: True})
        self.options = dict(self.config)
        self.answer = None        # j/getoption's answer instead of {"bool": value}
        self.puts = []

    def monitors(self):
        return [{"name": n, "dpmsStatus": on} for n, on in self.dpms.items()]

    def set(self, name, on):
        self.calls.append((name, on))
        if self.refuse or name not in self.dpms:
            return False
        self.dpms[name] = on
        return True

    def get(self, name):
        return self.answer if self.answer is not None else self.options.get(name)

    def put(self, name, on):
        self.puts.append((name, on))
        if self.refuse:
            return False
        self.options[name] = on
        return True

    def move(self, option=MOVE):
        """A pointer move (or with KEY a key press) anywhere."""
        if self.options.get(option) and not all(self.dpms.values()):
            self.dpms = dict.fromkeys(self.dpms, True)

    def reload(self, **config):
        """hyprctl reload / a theme switch: the config's values again."""
        self.config.update({MOVE if k == "move" else KEY: v for k, v in config.items()})
        self.options = dict(self.config)


class PauseCase(unittest.TestCase):
    """A Pause on a FakeHypr, its files in a temporary folder."""

    def make(self, *names, off=(), config=None):
        self.h = FakeHypr(*names, off=off, config=config)
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.path = self.tmp / "omacvm/paused-displays"
        self.wake = self.tmp / "omacvm/paused-wake"
        self.t = [1000.0]
        # (an agent without the guard: the same tests show what it does)
        extra = {"guard": self.guard()} if hasattr(od, "WakeGuard") else {}
        p = od.Pause(set_dpms=self.h.set, monitors=self.h.monitors, path=self.path, clock=lambda: self.t[0],
                     **extra)
        patcher = mock.patch.object(od, "log", lambda m: None)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.t[0] += od.CAST_SETTLE   # past the start's share settle
        return p

    def guard(self):
        return od.WakeGuard(get=self.h.get, put=self.h.put, path=self.wake)


class PauseTest(PauseCase):
    """Pause drawing while hidden: the Mac's "unseen" list -> DPMS of those outputs."""

    def test_unseen_off_seen_on(self):
        p = self.make("Virtual-1", "NOTCH")
        p.mac(["Virtual-1"])
        p.apply()
        self.assertEqual(self.h.dpms, {"Virtual-1": False, "NOTCH": True})
        self.assertEqual(json.loads(self.path.read_text()), ["Virtual-1"])
        p.mac([])
        p.apply()
        self.assertEqual(self.h.dpms, {"Virtual-1": True, "NOTCH": True})
        self.assertFalse(self.path.exists())

    def test_only_mac_outputs_and_only_known_ones(self):
        # Not a Virtual-N name: never touched; an output Hyprland does not have: no call at all
        # (Hyprland's dpms with an unknown monitor would turn every display off).
        p = self.make("Virtual-1", "NOTCH")
        p.mac(["NOTCH", "Virtual-2", 3, None, 'Virtual-1" })'])
        p.apply()
        self.assertEqual(self.h.calls, [])
        self.assertEqual(self.h.dpms, {"Virtual-1": True, "NOTCH": True})

    def test_the_guests_own_dpms_off_is_left_alone(self):
        # Omarchy's idle turned the display off before: the agent did not, so it never turns it on.
        p = self.make("Virtual-1", off=("Virtual-1",))
        p.mac(["Virtual-1"])
        p.apply()
        p.mac([])
        p.apply()
        self.assertEqual(self.h.calls, [])
        self.assertFalse(self.h.dpms["Virtual-1"])

    def test_turned_on_by_someone_else_while_unseen_goes_off_again(self):
        p = self.make("Virtual-1")
        p.mac(["Virtual-1"])
        p.apply()
        self.h.dpms["Virtual-1"] = True        # a key press (key_press_enables_dpms)
        p.apply()                              # the next look
        self.assertFalse(self.h.dpms["Virtual-1"])
        p.mac([])
        p.apply()
        self.assertTrue(self.h.dpms["Virtual-1"])

    def test_seen_again_after_someone_turned_it_on(self):
        p = self.make("Virtual-1")
        p.mac(["Virtual-1"])
        p.apply()
        self.h.dpms["Virtual-1"] = True
        p.mac([])
        p.apply()
        self.assertEqual(self.h.calls, [("Virtual-1", False)])
        self.assertEqual(p.paused, set())

    def test_a_share_of_the_output_keeps_it_drawing(self):
        p = self.make("Virtual-1", "Virtual-2")
        for on, kind, name in od.screencasts(b"screencast>>1,monitor\nscreencastv2>>1,monitor,Virtual-1\n"):
            p.cast(on, kind, name)
        p.mac(["Virtual-1", "Virtual-2"])
        p.apply()
        self.assertEqual(self.h.dpms, {"Virtual-1": True, "Virtual-2": False})
        for on, kind, name in od.screencasts(b"screencastv2>>0,monitor,Virtual-1\n"):
            p.cast(on, kind, name)
        p.apply()
        self.assertEqual(self.h.dpms, {"Virtual-1": False, "Virtual-2": False})

    def test_a_share_starting_while_paused_turns_it_on(self):
        p = self.make("Virtual-1")
        p.mac(["Virtual-1"])
        p.apply()
        p.cast(True, "monitor", "Virtual-1")
        p.apply()
        self.assertTrue(self.h.dpms["Virtual-1"])

    def test_a_window_share_keeps_every_output_drawing(self):
        p = self.make("Virtual-1", "Virtual-2")
        p.cast(True, "window", "5a3b1c")
        p.mac(["Virtual-1", "Virtual-2"])
        p.apply()
        self.assertEqual(self.h.calls, [])
        p.cast(False, "window", "5a3b1c")
        p.apply()
        self.assertEqual(self.h.dpms, {"Virtual-1": False, "Virtual-2": False})

    def test_shares_lost_with_the_event_socket(self):
        # The share's end may be lost with the socket: forgotten, but nothing goes off for CAST_SETTLE
        # (a share that runs on announces nothing new).
        p = self.make("Virtual-1")
        p.cast(True, "monitor", "Virtual-1")
        p.casts_lost()
        p.mac(["Virtual-1"])
        p.apply()
        self.assertTrue(self.h.dpms["Virtual-1"])
        self.t[0] += od.CAST_SETTLE
        p.apply()
        self.assertFalse(self.h.dpms["Virtual-1"])

    def test_nothing_off_right_after_a_start(self):
        h = FakeHypr("Virtual-1")
        t = [50.0]
        p = od.Pause(set_dpms=h.set, monitors=h.monitors, path=pathlib.Path("/nonexistent/omacvm-test/p"),
                     clock=lambda: t[0])
        with mock.patch.object(od, "log", lambda m: None):
            p.mac(["Virtual-1"])
            p.apply()
            self.assertTrue(h.dpms["Virtual-1"])
            self.assertEqual(p.due_at(), 50.0 + od.CAST_SETTLE)
            t[0] += od.CAST_SETTLE
            p.tick()
        self.assertFalse(h.dpms["Virtual-1"])

    def test_the_lease_runs_out(self):
        # The Mac says "unseen" again every 5 s; a lost "seen" (or a QEMU gone) must not leave it dark.
        p = self.make("Virtual-1")
        p.mac(["Virtual-1"])
        p.apply()
        self.assertEqual(p.due_at(), self.t[0] + od.LEASE)
        self.t[0] += od.LEASE - 1
        p.mac(["Virtual-1"])           # renewed
        self.t[0] += od.LEASE - 1
        p.tick()
        self.assertFalse(self.h.dpms["Virtual-1"])
        self.t[0] += 2
        p.tick()
        self.assertTrue(self.h.dpms["Virtual-1"])
        self.assertEqual(p.unseen, set())
        self.assertIsNone(p.due_at())

    def test_the_agent_says_it_can_pause(self):
        with mock.patch("sys.stdout", new_callable=__import__("io").StringIO) as out, \
             mock.patch.object(od, "PAUSED", pathlib.Path("/nonexistent/omacvm-test/paused")), \
             mock.patch.object(od, "WAKE", pathlib.Path("/nonexistent/omacvm-test/wake")):
            self.assertEqual(od.main(["omacvm-displays", "pause"]), 0)
        self.assertEqual(json.loads(out.getvalue()), {"able": True, "paused": [], "wake_off": []})
        src = (HERE.parent / "omacvm-displays").read_text()
        self.assertEqual(src.count('self.send({"hello": 1, "external": self.external, "pause": 1})'), 2)

    def test_screenshots_count_up_and_down(self):
        p = self.make("Virtual-1")
        p.cast(True, "monitor", "Virtual-1")
        p.cast(True, "monitor", "Virtual-1")
        p.cast(False, "monitor", "Virtual-1")
        self.assertIn(("monitor", "Virtual-1"), p.casts)
        p.cast(False, "monitor", "Virtual-1")
        p.cast(False, "monitor", "Virtual-1")   # an end without a start: not below zero
        self.assertEqual(p.casts, {})

    def test_a_restarted_agent_turns_its_displays_on(self):
        p = self.make("Virtual-1", "Virtual-2")
        p.mac(["Virtual-1"])
        p.apply()
        q = od.Pause(set_dpms=self.h.set, monitors=self.h.monitors, path=self.path, guard=self.guard())
        q.restore()
        self.assertTrue(self.h.dpms["Virtual-1"])
        self.assertFalse(self.path.exists())

    def test_refused_turn_on_is_tried_again(self):
        p = self.make("Virtual-1")
        p.mac(["Virtual-1"])
        p.apply()
        self.h.refuse = True
        p.mac([])
        p.apply()
        self.assertEqual(p.paused, {"Virtual-1"})
        self.h.refuse = False
        p.apply()
        self.assertTrue(self.h.dpms["Virtual-1"])
        self.assertEqual(p.paused, set())

    def test_no_hyprland_nothing_happens(self):
        p = od.Pause(set_dpms=lambda n, o: self.fail("called"), monitors=lambda: None,
                     path=pathlib.Path("/nonexistent/omacvm-test/paused"))
        p.mac(["Virtual-1"])
        p.apply()

    def test_the_agent_takes_the_message(self):
        a = od.Agent.__new__(od.Agent)
        a.pause = mock.Mock()
        with mock.patch.object(od, "write_state") as ws, mock.patch.object(od, "run_sync") as rs:
            a.on_line(b'{"unseen": ["Virtual-1"]}')
        a.pause.mac.assert_called_once_with(["Virtual-1"])
        a.pause.apply.assert_called_once_with()
        ws.assert_not_called()
        rs.assert_not_called()


class PauseNotesTest(PauseCase):
    """The journal says why a display the Mac called unseen is not off (the
    user's 2026-11-07 VM: 20 minutes out of sight, never paused, no line
    saying why), once until that changes: the Mac's lease every 5 s adds none."""

    def lines(self, p, looks=6):
        """The agent's journal lines while the Mac says "unseen" looks times, 5 s apart."""
        with mock.patch.object(od, "log") as log:
            for _ in range(looks):
                p.mac(["Virtual-1"])
                p.apply()
                self.t[0] += 5
        return [c.args[0] for c in log.call_args_list]

    def test_a_normal_pause_adds_no_note(self):
        p = self.make("Virtual-1")
        self.assertEqual(self.lines(p), ["drawing paused on Virtual-1: its Mac window is out of sight",
                                         "Hyprland's wake on key presses and pointer moves off while a display is paused"])

    def test_a_window_share_is_named_once(self):
        p = self.make("Virtual-1")
        p.cast(True, "window", "5a3b1c")
        got = self.lines(p)
        self.assertEqual(got, ["drawing not paused on Virtual-1: a window share is running (window 5a3b1c): "
                               "it may be on any display"])
        p.cast(False, "window", "5a3b1c")
        self.assertIn("drawing paused on Virtual-1: its Mac window is out of sight", self.lines(p, 1))
        # Seen, then out of sight again with a share: said again for the new period.
        with mock.patch.object(od, "log"):
            p.mac([])
            p.apply()
        p.cast(True, "window", "77aa")
        self.assertEqual(len([l for l in self.lines(p) if "window share" in l]), 1)

    def test_a_share_of_the_output_is_named_once(self):
        p = self.make("Virtual-1", "Virtual-2")
        p.cast(True, "monitor", "Virtual-1")
        with mock.patch.object(od, "log") as log:
            for _ in range(4):
                p.mac(["Virtual-1", "Virtual-2"])
                p.apply()
        got = [c.args[0] for c in log.call_args_list]
        self.assertEqual([l for l in got if "not paused" in l],
                         ["drawing not paused on Virtual-1: a share of it is running"])
        self.assertFalse(self.h.dpms["Virtual-2"])

    def test_a_refused_dpms_request_is_said_once_with_hyprlands_answer(self):
        p = self.make("Virtual-1")
        p.failed = lambda: "no answer from Hyprland in 2 s"
        self.h.refuse = True
        got = self.lines(p)
        self.assertEqual(got, ["drawing not paused on Virtual-1: Hyprland did not turn it off "
                               "(no answer from Hyprland in 2 s); trying again at the next word"])
        self.h.refuse = False
        self.assertEqual(self.lines(p, 1)[0], "drawing paused on Virtual-1: its Mac window is out of sight")
        self.h.refuse = True                       # refused again later in the same period: said again
        self.h.dpms["Virtual-1"] = True            # a key press turned it on
        self.assertEqual(len(self.lines(p)), 1)

    def test_no_answer_for_the_outputs_is_said_once(self):
        p = self.make("Virtual-1")
        p.monitors = lambda: None
        self.assertEqual(self.lines(p), ["drawing not paused: no answer from Hyprland for its outputs"])

    def test_a_display_the_guest_turned_off_is_said_once(self):
        p = self.make("Virtual-1", off=("Virtual-1",))
        self.assertEqual(self.lines(p), ["drawing not paused on Virtual-1: the guest had turned it off itself"])
        self.assertEqual(self.h.calls, [])

    def test_a_refused_turn_on_is_said_once(self):
        p = self.make("Virtual-1")
        self.lines(p, 1)
        self.h.refuse = True
        with mock.patch.object(od, "log") as log:
            for _ in range(5):
                p.mac([])
                p.apply()
        got = [c.args[0] for c in log.call_args_list]
        self.assertEqual(got, ["Virtual-1 not on again yet: Hyprland did not turn it on; trying again"])

    def test_at_most_ten_notes_a_minute(self):
        self.t = [1000.0]
        n = od.Notes(clock=lambda: self.t[0])
        with mock.patch.object(od, "log") as log:
            for i in range(15):
                n.say(f"k{i}", f"note {i}")
        got = [c.args[0] for c in log.call_args_list]
        self.assertEqual(got[:od.NOTES_MAX], [f"note {i}" for i in range(od.NOTES_MAX)])
        self.assertEqual(got[od.NOTES_MAX:], ["more notes on the pause this minute are left out"])
        self.t[0] += 60
        with mock.patch.object(od, "log") as log:
            n.say("k20", "note 20")
        self.assertEqual([c.args[0] for c in log.call_args_list], ["note 20"])

    def test_a_note_left_out_by_the_cap_is_said_after_the_minute(self):
        self.t = [1000.0]
        n = od.Notes(clock=lambda: self.t[0])
        with mock.patch.object(od, "log"):
            for i in range(od.NOTES_MAX):
                n.say(f"k{i}", f"note {i}")
        with mock.patch.object(od, "log") as log:
            n.say("late", "the late note")             # capped: left out
            self.t[0] += 5
            n.say("late", "the late note")             # the next look, same minute: still left out
        self.assertEqual(log.call_args_list, [])
        self.t[0] += 60
        with mock.patch.object(od, "log") as log:
            n.say("late", "the late note")             # the next minute: said
            n.say("late", "the late note")             # and then once only
        self.assertEqual([c.args[0] for c in log.call_args_list], ["the late note"])

    def test_what_hyprland_said_to_a_failed_dpms_request(self):
        for reply, want in ((None, "no answer from Hyprland in 2 s"), ("error: no such monitor\n",
                                                                      "Hyprland said 'error: no such monitor'")):
            with mock.patch.object(od, "hypr_request", return_value=reply):
                self.assertFalse(od.dpms("Virtual-1", False))
            self.assertEqual(od.DPMS_FAILED, want)
        with mock.patch.object(od, "hypr_request", return_value="ok"):
            self.assertTrue(od.dpms("Virtual-1", False))


class WakeGuardTest(PauseCase):
    """While the agent holds a display off, Hyprland's wake on moves and keys
    is off (the user's 2026-10-28 two-display case: every move on the LG woke
    the paused built-in output, the Mac's next "unseen" turned it off again)."""

    def test_a_move_on_another_display_leaves_the_paused_one_off(self):
        p = self.make("Virtual-1", "Virtual-2")
        p.mac(["Virtual-1"])
        p.apply()
        for _ in range(10):
            self.h.move()
            self.h.move(KEY)
            self.assertFalse(self.h.dpms["Virtual-1"])
            self.assertTrue(self.h.dpms["Virtual-2"])
            self.t[0] += 5
            p.mac(["Virtual-1"])        # the Mac's lease
            p.apply()
        self.assertEqual(self.h.calls, [("Virtual-1", False)])   # one turn off, no fight
        self.assertEqual(json.loads(self.wake.read_text()), {MOVE: True, KEY: True})

    def test_options_back_as_found_when_seen_again(self):
        # The person's own choice (key presses do not wake) stays theirs.
        p = self.make("Virtual-1", "Virtual-2", config={MOVE: True, KEY: False})
        p.mac(["Virtual-1"])
        p.apply()
        self.assertEqual(self.h.options, {MOVE: False, KEY: False})
        self.assertEqual(self.h.puts, [(MOVE, False)])
        p.mac([])
        p.apply()
        self.assertTrue(self.h.dpms["Virtual-1"])
        self.assertEqual(self.h.options, {MOVE: True, KEY: False})
        self.assertFalse(self.wake.exists())
        self.h.move()   # back to Hyprland's normal: a move wakes displays again
        self.assertEqual(self.h.puts, [(MOVE, False), (MOVE, True)])

    def test_both_off_already_nothing_touched(self):
        p = self.make("Virtual-1", config={MOVE: False, KEY: False})
        p.mac(["Virtual-1"])
        p.apply()
        p.mac([])
        p.apply()
        self.assertEqual(self.h.puts, [])
        self.assertFalse(self.wake.exists())

    def test_an_unknown_answer_touches_nothing(self):
        p = self.make("Virtual-1")
        self.h.answer = "yes"
        p.mac(["Virtual-1"])
        p.apply()
        self.assertFalse(self.h.dpms["Virtual-1"])
        self.assertEqual(self.h.puts, [])

    def test_a_config_reload_turns_them_off_again(self):
        # A theme switch reloads Omarchy's config: its true is back.
        p = self.make("Virtual-1", "Virtual-2")
        p.mac(["Virtual-1"])
        p.apply()
        self.h.reload()
        self.assertTrue(self.h.options[MOVE])
        p.guard.recheck()
        p.apply()
        self.assertEqual(self.h.options, {MOVE: False, KEY: False})
        self.h.move()
        self.assertFalse(self.h.dpms["Virtual-1"])
        p.mac([])
        p.apply()
        self.assertEqual(self.h.options, {MOVE: True, KEY: True})

    def test_a_reload_that_turns_one_off_is_not_undone(self):
        p = self.make("Virtual-1")
        p.mac(["Virtual-1"])
        p.apply()
        self.h.reload(key=False)       # the person turned key wake off in their config
        p.guard.recheck()
        p.apply()
        p.mac([])
        p.apply()
        self.assertEqual(self.h.options, {MOVE: True, KEY: False})

    def test_a_restarted_agent_puts_them_back(self):
        p = self.make("Virtual-1", "Virtual-2")
        p.mac(["Virtual-1"])
        p.apply()
        self.assertEqual(self.h.options, {MOVE: False, KEY: False})
        q = od.Pause(set_dpms=self.h.set, monitors=self.h.monitors, path=self.path, guard=self.guard())
        q.restore()
        self.assertEqual(self.h.options, {MOVE: True, KEY: True})
        self.assertFalse(self.wake.exists())
        self.assertTrue(self.h.dpms["Virtual-1"])

    def test_not_taken_now_tried_again(self):
        p = self.make("Virtual-1")
        self.h.refuse = True
        p.mac(["Virtual-1"])
        p.apply()                      # DPMS refused too: nothing paused, nothing held
        self.h.refuse = False
        p.apply()
        self.assertEqual(self.h.options, {MOVE: False, KEY: False})
        self.h.refuse = True
        p.mac([])
        p.apply()                      # the put back refused: kept, the agent stays busy
        self.assertEqual(self.h.options, {MOVE: False, KEY: False})
        self.assertTrue(p.busy())
        self.h.refuse = False
        p.apply()
        self.assertEqual(self.h.options, {MOVE: True, KEY: True})
        self.assertFalse(p.busy())

    def test_the_guests_idle_on_another_display_gets_its_wake(self):
        # Omarchy's idle turned the LG's output off too: a move must wake it as usual.
        p = self.make("Virtual-1", "Virtual-2")
        p.mac(["Virtual-1"])
        p.apply()
        self.h.dpms["Virtual-2"] = False
        self.t[0] += 5
        p.mac(["Virtual-1"])
        p.apply()
        self.assertEqual(self.h.options, {MOVE: True, KEY: True})
        self.h.move()                  # the person is back: everything on
        self.assertTrue(self.h.dpms["Virtual-2"])
        p.apply()                      # the next look: the paused one off again, held again
        self.assertFalse(self.h.dpms["Virtual-1"])
        self.assertEqual(self.h.options, {MOVE: False, KEY: False})

    def test_the_agent_shows_what_it_holds(self):
        p = self.make("Virtual-1")
        p.mac(["Virtual-1"])
        p.apply()
        with mock.patch("sys.stdout", new_callable=__import__("io").StringIO) as out, \
             mock.patch.object(od, "PAUSED", self.path), mock.patch.object(od, "WAKE", self.wake):
            self.assertEqual(od.main(["omacvm-displays", "pause"]), 0)
        self.assertEqual(json.loads(out.getvalue()),
                         {"able": True, "paused": ["Virtual-1"], "wake_off": [KEY, MOVE]})

    def test_getoption_bool_and_int(self):
        for answer, value in (({"option": MOVE, "bool": True, "set": True}, True), ({"bool": False}, False),
                              ({"int": 1}, True), ({"int": 0}, False), ({"int": 2}, None),
                              ({"str": "1"}, None), ({"bool": "yes"}, None), (None, None), ([], None)):
            with mock.patch.object(od, "hypr_json", lambda c, a=answer: a):
                self.assertIs(od.hypr_bool(MOVE), value, answer)

    def test_set_through_hyprlands_lua(self):
        sent = []
        with mock.patch.object(od, "hypr_request", lambda c: sent.append(c) or "ok"), \
             mock.patch.object(od, "hypr_json", lambda c: {"bool": False}):
            self.assertTrue(od.set_hypr_bool(MOVE, False))
            self.assertFalse(od.set_hypr_bool(KEY, True))    # Hyprland still says false
            self.assertFalse(od.set_hypr_bool("misc:x }) os.exit(", False))
        self.assertEqual(sent, ["eval hl.config({ misc = { mouse_move_enables_dpms = false } })",
                                "eval hl.config({ misc = { key_press_enables_dpms = true } })"])

    def test_the_agent_hears_a_reload(self):
        a = od.Agent.__new__(od.Agent)
        a.pause = mock.Mock()
        a.pause.busy.return_value = True
        with mock.patch.object(od.Agent, "layout_changed"), mock.patch.object(od.Agent, "soon"):
            a.on_events(b"activewindow>>x,y\nconfigreloaded>>\n")
        a.pause.guard.recheck.assert_called_once_with()
        a.pause.apply.assert_called_once_with()


class Idle(unittest.TestCase):
    """The agent sleeps until something is due: no once-a-second wake-up."""

    def agent(self, events=True, watch_ok=True):
        a = od.Agent.__new__(od.Agent)
        a.events = object() if events else None
        a.check_at = 0.0
        a.last_check = 1000.0
        a.last_report = 1000.0
        a.follow_until = 0.0
        a.looks = []
        a.repair = None
        a.config_watch = mock.Mock(ok=watch_ok)
        return a

    def test_idle_sleeps_until_the_layout_compare(self):
        self.assertEqual(self.agent().timeout(1000.0), od.REPORT_EVERY)
        self.assertEqual(self.agent().timeout(1004.0), od.REPORT_EVERY - 4)
        self.assertGreater(od.REPORT_EVERY, 5.0)   # no frequent wake-up on an idle desktop

    def test_following_a_change_twice_a_second(self):
        a = self.agent()
        a.follow_until = 1000.0 + od.FOLLOW
        self.assertEqual(a.timeout(1000.0), od.FOLLOW_EVERY)
        a.last_report = 1000.0 + od.FOLLOW                   # the last compare while following
        self.assertEqual(a.timeout(1000.0 + od.FOLLOW + 1), od.REPORT_EVERY - 1)

    def test_without_hyprland_events_more_often(self):
        self.assertEqual(self.agent(events=False).timeout(1000.0), od.SAFETY_WITHOUT_EVENTS)

    def test_due_check_and_looks_come_first(self):
        a = self.agent()
        a.check_at = 1000.3
        self.assertAlmostEqual(a.timeout(1000.0), 0.3)
        a = self.agent()
        a.looks = [1012.0, 1004.0]
        self.assertEqual(a.timeout(1000.0), 4.0)

    def test_overdue_is_zero(self):
        a = self.agent()
        a.looks = [990.0]
        self.assertEqual(a.timeout(1000.0), 0.0)

    def test_once_a_second_while_needed(self):
        self.assertEqual(self.agent(watch_ok=False).timeout(1000.0), 1.0)   # no inotify
        a = self.agent()
        a.repair = object()                                                  # a shell restart runs
        self.assertEqual(a.timeout(1000.0), 1.0)

    def test_shell_event(self):
        self.assertTrue(od.shell_event(b"activewindow>>a,b\nopenlayer>>omarchy-background\n"))
        self.assertFalse(od.shell_event(b"closelayer>>notifications\nworkspace>>2\n"))
        self.assertFalse(od.layout_event(b"openlayer>>omarchy-background\n"))


class StaleLayout(unittest.TestCase):
    """The Air, 3.0.0: a config reload moved Virtual-1 "auto" right of NOTCH,
    then display-sync and Omanotch moved them back with hyprctl eval (no
    socket2 event). The agent's report from the middle of that stayed for
    30 s, and QEMU kept the pointer in the left half of the screen."""

    MID = [{"name": "NOTCH", "x": 1470, "y": -33, "width": 1470.0, "height": 33.0},
           {"name": "Virtual-1", "x": 0, "y": 0, "width": 1470.0, "height": 923.0}]
    BACK = [{"name": "NOTCH", "x": 0, "y": -33, "width": 1470.0, "height": 33.0},
            {"name": "Virtual-1", "x": 0, "y": 0, "width": 1470.0, "height": 923.0}]

    def setUp(self):
        self.clock = [1000.0]
        self.layout = list(self.MID)
        self.sent = []
        a = od.Agent.__new__(od.Agent)
        a.events = object()
        a.check_at = 0.0
        a.last_check = 0.0
        a.last_report = 0.0
        a.follow_until = 0.0
        a.reported = None
        a.looks = []
        a.suspect = None
        a.repair = None
        a.config_watch = mock.Mock(ok=True)
        a.send = self.sent.append
        a.watch_shell = lambda: None
        a.check_desktop = lambda: None
        self.agent = a
        for patcher in (mock.patch.object(od.time, "monotonic", lambda: self.clock[0]),
                        mock.patch.object(od, "monitors", lambda: list(self.layout))):
            patcher.start()
            self.addCleanup(patcher.stop)

    def run_until(self, end):
        """The agent's loop without select: sleep its timeout, do what is due."""
        while self.clock[0] < end:
            self.clock[0] = min(end, self.clock[0] + max(self.agent.timeout(self.clock[0]), 0.01))
            self.agent.due()

    def reported_at(self, layout, start, limit):
        while self.clock[0] < start + limit:
            self.run_until(self.clock[0] + 0.05)
            if self.sent and self.sent[-1] == {"monitors": layout}:
                return self.clock[0] - start
        return None

    def test_move_after_a_restart_mid_reload(self):
        # The agent restarts and reports the passing layout at once ...
        self.agent.follow()
        self.agent.due()
        self.assertEqual(self.sent, [{"monitors": self.MID}])
        # ... then NOTCH moves back with no event: reported within a second.
        self.run_until(1000.4)
        self.layout = list(self.BACK)
        took = self.reported_at(self.BACK, 1000.4, 2.0)
        self.assertIsNotNone(took)
        self.assertLessEqual(took, od.FOLLOW_EVERY + 0.06)

    def test_move_after_a_reload_event(self):
        self.agent.due()
        self.run_until(1020.0)
        self.agent.layout_changed()          # socket2 configreloaded
        self.agent.soon(0.3)
        self.run_until(1022.0)
        self.layout = list(self.BACK)        # moved back 2 s later, no event
        took = self.reported_at(self.BACK, 1022.0, 2.0)
        self.assertIsNotNone(took)
        self.assertLessEqual(took, od.FOLLOW_EVERY + 0.06)

    def test_move_on_an_idle_desktop_is_reported_too(self):
        self.agent.due()
        self.run_until(1100.0)               # long after any change
        sends = len(self.sent)
        self.layout = list(self.BACK)
        took = self.reported_at(self.BACK, 1100.0, od.REPORT_EVERY + 1)
        self.assertIsNotNone(took)
        self.assertLessEqual(took, od.REPORT_EVERY + 0.06)
        self.assertEqual(len(self.sent), sends + 1)

    def test_same_layout_sends_nothing(self):
        self.agent.follow()
        self.run_until(1060.0)
        self.assertEqual(self.sent, [{"monitors": self.MID}])


class PokeTest(unittest.TestCase):
    def test_poke_wakes_the_agent(self):
        import select
        import tempfile
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            path = pathlib.Path(tmp) / "omacvm" / "displays.poke"
            od.poke(path)                                # no agent: nothing happens
            p = od.Poke(path)
            self.addCleanup(p.close)
            self.assertTrue(p.ok)
            self.assertEqual(select.select([p], [], [], 0)[0], [])
            self.assertFalse(p.drain())
            od.poke(path)
            od.poke(path)
            self.assertEqual(select.select([p], [], [], 1)[0], [p])
            self.assertTrue(p.drain())                   # both read at once
            self.assertEqual(select.select([p], [], [], 0)[0], [])
            p2 = od.Poke(path)                           # a restarted agent takes the path over
            self.addCleanup(p2.close)
            self.assertTrue(p2.ok)
            od.poke(path)
            self.assertEqual(select.select([p2], [], [], 1)[0], [p2])

    def test_lua_hook_pokes(self):
        lua = (HERE.parent / "omacvm_app.lua").read_text()
        self.assertIn('hl.on("monitor.layout_changed"', lua)
        self.assertIn("/usr/local/bin/omacvm-displays poke", lua)


class RefreshWidget(unittest.TestCase):
    def test_installer_rewriting_the_widget_does_not_stop_the_agent(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            widget = tmp / "omacvm.monitor"
            widget.mkdir()
            (widget / ".source-sha256").mkdir()          # read_text fails like a file gone midway
            build = tmp / "build.py"
            build.write_text("")
            panel = tmp / "monitor"
            panel.mkdir()
            (panel / "Panel.qml").write_text("x")
            with mock.patch.object(od, "WIDGET", widget), mock.patch.object(od, "WIDGET_BUILD", build), \
                    mock.patch.object(od, "OMARCHY_PANEL", panel), \
                    mock.patch.object(od.subprocess, "run") as run, mock.patch.object(od, "log"):
                od.refresh_widget()
                run.assert_not_called()

    @staticmethod
    def stale(tmp):
        """A widget built from an older Omarchy panel: (widget, build, panel)."""
        widget = tmp / "omacvm.monitor"
        widget.mkdir()
        (widget / ".source-sha256").write_text("old\n")
        build = tmp / "build.py"
        build.write_text("")
        panel = tmp / "monitor"
        panel.mkdir()
        (panel / "Panel.qml").write_text("x")
        return widget, build, panel

    def test_the_stamp_is_build_pys_and_counts_the_whole_panel_folder(self):
        # Omarchy 4.6's panel has a Model.js beside Panel.qml, which build.py
        # copies into the widget: an update of Model.js alone rebuilds it too.
        build = HERE.parent / "monitor-widget/build.py"
        omarchy = HERE.parents[2] / "tests/omarchy-shell/omarchy-1b37ae97/shell/plugins/panels/monitor"
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            panel, widget = tmp / "monitor", tmp / "omacvm.monitor"
            shutil.copytree(omarchy, panel)
            subprocess.run([sys.executable, str(build), str(widget), str(panel)], check=True,
                           capture_output=True)
            with mock.patch.object(od, "WIDGET", widget), mock.patch.object(od, "WIDGET_BUILD", build), \
                    mock.patch.object(od, "OMARCHY_PANEL", panel), \
                    mock.patch.object(od, "session_state", return_value="open"), \
                    mock.patch.object(od.subprocess, "run") as run, mock.patch.object(od, "log"):
                od.refresh_widget()
                run.assert_not_called()                     # built from this panel: nothing to do
                (panel / "Model.js").write_text((panel / "Model.js").read_text() + "\n")
                od.refresh_widget()
                self.assertEqual(run.call_args_list[0].args[0], [sys.executable, str(build), str(widget)])

    def refresh(self, states):
        """refresh_widget with the session in these states, one per look: the commands run."""
        with tempfile.TemporaryDirectory() as tmp:
            widget, build, panel = self.stale(pathlib.Path(tmp))
            with mock.patch.object(od, "WIDGET", widget), mock.patch.object(od, "WIDGET_BUILD", build), \
                    mock.patch.object(od, "OMARCHY_PANEL", panel), \
                    mock.patch.object(od, "session_state", side_effect=states), \
                    mock.patch.object(od.time, "sleep"), \
                    mock.patch.object(od.subprocess, "run") as run, mock.patch.object(od, "log"):
                od.refresh_widget()
                return [c.args[0] for c in run.call_args_list]

    def test_not_while_the_session_is_locked(self):
        # A write in the plugins folder or a rescan would reload Omarchy's
        # lock screen without its password field (omarchy-mac 4.0.3).
        self.assertEqual(self.refresh(["locked"]), [])
        self.assertEqual(self.refresh(["busy"] * 21), [])          # never answered in 20 s

    def test_open_no_shell_or_a_shell_that_answers_in_time(self):
        for states in (["open"], ["down"], ["busy", "busy", "open"]):
            ran = self.refresh(states)
            self.assertEqual(len(ran), 2, states)
            self.assertEqual(ran[1], ["omarchy-shell", "-q", "shell", "rescanPlugins"])

    def test_session_state_reads_session_lock_sh(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = pathlib.Path(tmp) / "session-lock.sh"
            with mock.patch.object(od, "SESSION_LOCK", script):
                self.assertEqual(od.session_state(), "open")         # not there: as before
                script.write_text("echo locked\n")
                self.assertEqual(od.session_state(), "locked")
                script.write_text("echo something else\n")
                self.assertEqual(od.session_state(), "open")

    def test_a_shell_that_takes_no_calls_is_busy(self):
        # session-lock.sh still waiting on the shell after 15 s: busy, as its
        # own word for a shell that runs and does not answer (not open).
        with mock.patch.object(od.subprocess, "run", side_effect=od.subprocess.TimeoutExpired("bash", 15)):
            self.assertEqual(od.session_state(), "busy")
        with mock.patch.object(od.subprocess, "run", side_effect=OSError("no bash")):
            self.assertEqual(od.session_state(), "open")             # no bash, no script: as before


class AgentStart(unittest.TestCase):
    def test_the_display_sync_does_not_wait_for_the_widget(self):
        # The first start after an Omarchy update that changed the display
        # panel, with a busy shell: the widget's rebuild waits for the shell,
        # the agent (the hello to the Mac, the display sync) starts at once.
        import threading
        order, widget_done, agent_ran = [], threading.Event(), threading.Event()

        def widget():
            agent_ran.wait(5)
            order.append("widget rebuilt")
            widget_done.set()

        class FakeAgent:
            def run(self):
                order.append("agent")
                agent_ran.set()

            def stop(self, *_args):
                pass

        with tempfile.TemporaryDirectory() as tmp:
            port = pathlib.Path(tmp) / "port"
            port.write_text("")
            served = threading.Event()
            with mock.patch.object(od, "PORT", port), mock.patch.object(od, "refresh_widget", side_effect=widget), \
                    mock.patch.object(od, "Agent", FakeAgent), mock.patch.object(od.signal, "signal") as sig, \
                    mock.patch.object(od, "serve_display_locks", side_effect=lambda: served.set()):
                self.assertEqual(od.main(["omacvm-displays"]), 0)
                self.assertEqual(sig.call_args[0][0], od.signal.SIGTERM)   # [] to the Mac when stopped
                widget_done.wait(5)
                self.assertTrue(served.wait(5))   # org.freedesktop.ScreenSaver for Chromium, its own thread
        self.assertEqual(order, ["agent", "widget rebuilt"])


class ConfigWatchTest(unittest.TestCase):
    def test_wakes_on_a_change_or_falls_back(self):
        import select
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp) / "omacvm"
            w = od.ConfigWatch(folder)
            self.assertTrue(folder.is_dir())
            if not w.ok:
                # The guest is Linux: there a missing watch is a bug (CI runs
                # this on Linux too). Elsewhere the agent's fallback is all there is.
                self.assertNotEqual(sys.platform, "linux", "no inotify watch on Linux")
                self.skipTest("no inotify here (the agent looks once a second)")
            self.assertEqual(select.select([w], [], [], 0)[0], [])
            conf = folder / "displays.conf"
            tmpfile = folder / "displays.tmp"
            tmpfile.write_text("external=off\n")
            tmpfile.replace(conf)                       # what set_external does
            self.assertEqual(select.select([w], [], [], 1)[0], [w])
            w.drain()
            self.assertTrue(w.ok)
            self.assertEqual(select.select([w], [], [], 0)[0], [])
            conf.unlink()
            folder.rmdir()                              # the folder gone: the watch ends
            select.select([w], [], [], 1)
            w.drain()
            self.assertFalse(w.ok)


# Omarchy 4.5's monitors.lua (omarchy-settings 4.5.0-3, /usr/share/omarchy/config/hypr/monitors.lua)
# and the rule its omarchy-hyprland-monitor-scaling adds after the catch-all (persist_scale).
LUA_45 = """-- See https://wiki.hypr.land/Configuring/Basics/Monitors/
local omarchy_monitor_scale = "auto"
hl.monitor({ output = "", mode = "preferred", position = "auto", scale = omarchy_monitor_scale })

-- Configure a specific monitor.
-- hl.monitor({ output = "DP-2", mode = "2560x1440@144", position = "0x0", scale = 1 })

local omarchy_gdk_scale = 2
hl.env("GDK_SCALE", tostring(omarchy_gdk_scale))
"""
RULE_45 = 'hl.monitor({{ output = "Virtual-1", mode = "preferred", position = "auto", scale = {} }})\n'
# Omarchy 4.6's monitors.lua (config/hypr/monitors.lua, v4.6.0): no scale of
# Omarchy's; the panel's choices are saved per monitor in its own state file.
LUA_46 = """-- Scale, resolution and arrangement are set from the monitor panel in the top
-- bar, as are refresh rate and rotation, and saved for each monitor in
-- ~/.local/state/omarchy/monitors/settings.
-- omarchy_monitor_panel_settings = false
-- hl.monitor({ output = "", mode = "preferred", position = "auto", scale = 1.6 })
-- hl.env("GDK_SCALE", "1")
"""


class Scale(unittest.TestCase):
    """#355: every scale in "Full screen including notch". The agent tells the
    Mac the scale the main output wants; `scale` asks the Mac for a size that
    fits before Omarchy sets it."""

    def setUp(self):
        import tempfile
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(__import__("shutil").rmtree, self.tmp)
        self.lua = self.tmp / "monitors.lua"
        self.env = self.tmp / "host.env"
        self.builtin = self.tmp / "builtin"
        self.omarchy = self.tmp / "state/omarchy/monitors/settings"
        for target, value in [("CONFIG", self.tmp / "displays.conf"), ("MONITORS_LUA", self.lua), ("HOST_ENV", self.env),
                              ("BUILTIN", self.builtin), ("OMARCHY_MONITORS", self.omarchy)]:
            patcher = mock.patch.object(od, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        od.SAVED_SCALES.clear()
        # Omarchy before 4.6 unless a test says otherwise (not this machine's Omarchy).
        self.per_monitor = mock.patch.object(od, "omarchy_saves_per_monitor", return_value=False)
        self.per_monitor.start()
        self.addCleanup(self.per_monitor.stop)

    def test_wanted_scale(self):
        self.assertIsNone(od.wanted_scale())                          # no monitors.lua
        self.lua.write_text("local omarchy_monitor_scale = 1.6\nlocal omarchy_gdk_scale = 2\n")
        self.assertEqual(od.wanted_scale(), 1.6)
        self.lua.write_text("local omarchy_monitor_scale = 1.666667 -- clean\n")
        self.assertEqual(od.wanted_scale(), 1.666667)
        self.lua.write_text('local omarchy_monitor_scale = "auto"\n')
        self.assertIsNone(od.wanted_scale())
        self.lua.write_text("local omarchy_monitor_scale = 4\n")
        self.assertEqual(od.wanted_scale(), 4)
        self.lua.write_text("local omarchy_monitor_scale = 4.083333\n")
        self.assertIsNone(od.wanted_scale())                          # Omarchy's clean 4x: QEMU makes up to 4
        self.lua.write_text("local omarchy_monitor_scale = 0.5\n")
        self.assertIsNone(od.wanted_scale())                          # under 1

    def test_fullpanel_output(self):
        self.assertIsNone(od.fullpanel_output())                      # no host.env
        self.env.write_text("OMACVM_SCREEN=2940x1912\n")
        self.assertIsNone(od.fullpanel_output())                      # a normal start
        self.env.write_text("OMACVM_FULLPANEL=645.5x824.5x34x1470x956\n")
        self.assertEqual(od.fullpanel_output(), "Virtual-1")
        self.builtin.write_text("Virtual-2\n")
        self.assertEqual(od.fullpanel_output(), "Virtual-2")

    def test_fits(self):
        self.assertTrue(od.scale_fits(2944, 1912, 1.6))               # the 13" Air at 1.6
        self.assertFalse(od.scale_fits(2940, 1912, 1.6))              # its panel: not
        self.assertTrue(od.scale_fits(2940, 1915, 1.25))
        self.assertTrue(od.scale_fits(2940, 1912, 2))
        self.assertFalse(od.scale_fits(2940, 1912, 1.25))

    def agent(self):
        sent = []
        a = od.Agent.__new__(od.Agent)
        a.send = sent.append
        a.scale = None
        a.layout_changed = mock.Mock()
        a.soon = mock.Mock()
        return a, sent

    def test_agent_tells_the_mac(self):
        a, sent = self.agent()
        a.lua_scale = None
        a.lua_changed()
        self.assertEqual(sent, [])                                    # automatic: nothing
        self.lua.write_text("local omarchy_monitor_scale = 2\n")
        a.lua_changed()
        a.lua_changed()
        self.assertEqual(sent, [{"scale": 2.0}])                      # once
        a.on_poke([b"scale 1.6"])
        self.assertEqual(sent[-1], {"scale": 1.6})                    # picked: at once
        a.layout_changed.assert_not_called()
        a.on_poke([b"scale 9", b"scale x"])
        self.assertEqual(len(sent), 2)                                # nonsense: nothing
        a.on_poke([b"layout"])
        a.layout_changed.assert_called_once()

    def test_a_picked_scale_is_not_undone_by_the_old_file(self):
        # The MacBook Air, 2026-10-12: 1.25 picked while monitors.lua still said 1.6;
        # the next report sent 1.6 again and the Mac went back to 1.6's size.
        a, sent = self.agent()
        a.lua_scale = None
        self.lua.write_text("local omarchy_monitor_scale = 1.6\n")
        a.lua_changed()
        a.on_poke([b"scale 1.25"])
        a.lua_changed()                                               # the report, the file not written yet
        self.assertEqual(sent, [{"scale": 1.6}, {"scale": 1.25}])
        self.lua.write_text("local omarchy_monitor_scale = 1.25\n")  # Omarchy's command wrote it
        a.lua_changed()
        self.assertEqual(sent, [{"scale": 1.6}, {"scale": 1.25}])     # the same: nothing more
        self.lua.write_text("local omarchy_monitor_scale = 2\n")     # changed in the file (a key binding)
        a.lua_changed()
        self.assertEqual(sent[-1], {"scale": 2.0})

    def set_scale(self, sizes, fullpanel=True, focused="Virtual-1", value="1.6", output=None, others=()):
        """set_scale with the focused output's sizes one after the other (the Mac's change);
        OUTPUT named as Omarchy 4.6's panel does, OTHERS the outputs beside it (not focused)."""
        if fullpanel:
            self.env.write_text("OMACVM_FULLPANEL=645.5x824.5x34x1470x956\n")
        sizes = list(sizes)
        pokes, calls = [], []

        def monitors(cmd):
            w, h = sizes.pop(0) if len(sizes) > 1 else sizes[0]
            return [{"name": focused, "focused": True, "width": w, "height": h}] + \
                [{"name": name, "focused": False, "width": w, "height": h} for name in others]
        with mock.patch.object(od, "hypr_json", monitors), \
             mock.patch.object(od, "poke", lambda path=None, message=b"": pokes.append(message)), \
             mock.patch.object(od.subprocess, "call", lambda argv: calls.append(argv) or 0), \
             mock.patch.object(od.time, "sleep", lambda s: None), mock.patch("sys.stderr"):
            rc = od.set_scale(value, wait=0.5, output=output)
        return rc, pokes, calls

    def test_scale_in_fullpanel(self):
        self.lua.write_text(LUA_45)
        rc, pokes, calls = self.set_scale([(2940, 1912), (2940, 1912), (2944, 1912)])
        self.assertEqual((rc, pokes), (0, [b"scale 1.6\n"]))
        self.assertEqual(calls, [[od.SYNC, "--once"]])                # once the size fits
        self.assertIn("\nlocal omarchy_monitor_scale = 1.6\n", self.lua.read_text())

    def test_scale_elsewhere(self):
        # Window mode: no Mac size to wait for; Omarchy's clean value for the size now.
        self.lua.write_text(LUA_45)
        rc, pokes, calls = self.set_scale([(2940, 1840)], fullpanel=False)
        self.assertEqual((rc, pokes, calls), (0, [], [[od.SYNC, "--once"]]))
        self.assertIn("\nlocal omarchy_monitor_scale = 1.666667\n", self.lua.read_text())
        rc, pokes, calls = self.set_scale([(3840, 2160)], focused="Virtual-2")   # an external display
        self.assertEqual(pokes, [])
        rc, pokes, calls = self.set_scale([(3840, 2160)], fullpanel=False, focused="DP-1")   # not a VM output
        self.assertEqual(calls, [["omarchy-hyprland-monitor-scaling", "1.6"]])

    def test_scale_old_mac_falls_back(self):
        # An OmacVM.app without #355 never changes the size: Omarchy's nearest after the wait.
        self.lua.write_text(LUA_45)
        rc, pokes, calls = self.set_scale([(2940, 1912)])
        self.assertEqual(calls, [[od.SYNC, "--once"]])
        self.assertIn("\nlocal omarchy_monitor_scale = 2\n", self.lua.read_text())

    # #738: Omarchy 4.5's command keeps the scale in a rule for the output whose
    # "preferred" mode undid the Mac's size (1.6 -> 1.333, then 2).
    def test_main_scale_never_writes_omarchys_rule(self):
        user = 'hl.monitor({ output = "Virtual-2", mode = "1920x1080@60", position = "auto", scale = 1 })\n'
        self.lua.write_text(LUA_45 + RULE_45.format(2) + user)
        rc, pokes, calls = self.set_scale([(3024, 1964), (3024, 1968)])
        self.assertEqual((rc, calls), (0, [[od.SYNC, "--once"]]))
        text = self.lua.read_text()
        self.assertEqual(text, LUA_45.replace('local omarchy_monitor_scale = "auto"', "local omarchy_monitor_scale = 1.6")
                         + user)                                      # only the local; the user's rule stays
        self.assertEqual(od.wanted_scale(), 1.6)
        for value, size in (("1.25", (3025, 1965)), ("2", (3024, 1964)), ("1.333", (3024, 1964))):
            self.set_scale([size], value=value)
            self.assertEqual(od.wanted_scale(), round(od.clean_scale(float(value), *size), 6))
            self.assertNotIn('output = "Virtual-1"', self.lua.read_text())

    def test_main_scale_with_the_users_own_rule_is_omarchys(self):
        # A rule of the user's for Virtual-1 wins at every reload, so writing the
        # local would change nothing on screen: Omarchy's command, as before #738
        # (Omarchy 4.5 changes the scale in such a one-line rule).
        for own in ('hl.monitor({ output = "Virtual-1", mode = "3024x1964@120", position = "0x0", scale = 1 })\n',
                    'hl.monitor({ output = "Virtual-1", mode = "preferred", position = "auto", scale = 2 }) -- mine\n',
                    "hl.monitor({\n  output = 'Virtual-1',\n  scale = 2,\n})\n"):
            for fullpanel in (True, False):
                with self.subTest(own=own, fullpanel=fullpanel):
                    self.lua.write_text(LUA_45 + own)
                    rc, pokes, calls = self.set_scale([(3024, 1964), (3024, 1968)], fullpanel=fullpanel)
                    self.assertEqual((rc, calls), (0, [["omarchy-hyprland-monitor-scaling", "1.6"]]))
                    self.assertEqual(self.lua.read_text(), LUA_45 + own)
        # A commented-out rule, Omarchy's own rule or one for another output: not the user's.
        for other in ('-- hl.monitor({ output = "Virtual-1", mode = "3024x1964@120", position = "0x0", scale = 1 })\n',
                      RULE_45.format(2),
                      'hl.monitor({ output = "Virtual-2", mode = "preferred", position = "auto", scale = 1 })\n'):
            with self.subTest(other=other):
                self.lua.write_text(LUA_45 + other)
                rc, pokes, calls = self.set_scale([(3024, 1964), (3024, 1968)])
                self.assertEqual((rc, calls), (0, [[od.SYNC, "--once"]]))
                self.assertIn("\nlocal omarchy_monitor_scale = 1.6\n", self.lua.read_text())

    def test_main_scale_gdk_follows_the_lowest_output(self):
        self.lua.write_text(LUA_45)
        self.set_scale([(3024, 1968)])
        self.assertIn("\nlocal omarchy_gdk_scale = 2\n", self.lua.read_text())
        self.set_scale([(3024, 1968)], value="1")
        self.assertIn("\nlocal omarchy_gdk_scale = 1\n", self.lua.read_text())
        self.lua.write_text('local omarchy_monitor_scale = 2\nhl.env("GDK_SCALE", "2")\n')
        self.set_scale([(3024, 1964)], value="1", fullpanel=False)
        self.assertEqual(self.lua.read_text(), 'local omarchy_monitor_scale = 1\nhl.env("GDK_SCALE", "1")\n')

    def test_main_scale_without_omarchys_local_is_omarchys(self):
        # The user's own monitors.lua (no omarchy_monitor_scale): left to Omarchy's command.
        own = 'hl.monitor({ output = "", mode = "preferred", position = "auto", scale = 2 })\n'
        self.lua.write_text(own)
        rc, pokes, calls = self.set_scale([(3024, 1968)])
        self.assertEqual(calls, [["omarchy-hyprland-monitor-scaling", "1.6"]])
        self.assertEqual(self.lua.read_text(), own)

    def test_main_scale_keeps_a_symlink_and_its_mode(self):
        real = self.tmp / "dotfiles-monitors.lua"
        real.write_text(LUA_45)
        real.chmod(0o640)
        self.lua.symlink_to(real)
        self.set_scale([(3024, 1968)])
        self.assertTrue(self.lua.is_symlink())
        self.assertIn("local omarchy_monitor_scale = 1.6\n", real.read_text())
        self.assertEqual(real.stat().st_mode & 0o777, 0o640)
        self.assertEqual(sorted(p.name for p in self.tmp.iterdir() if p.name.startswith(".")), [])

    def test_wanted_scale_reads_omarchys_rule(self):
        self.lua.write_text(LUA_45 + RULE_45.format(1.6))
        self.assertEqual(od.wanted_scale(), 1.6)
        self.lua.write_text(LUA_45.replace('"auto"', "2") + RULE_45.format(1.25))
        self.assertEqual(od.wanted_scale(), 1.25)                     # Hyprland takes the named rule
        self.lua.write_text(LUA_45.replace('"auto"', "2") +
                            'hl.monitor({ output = "Virtual-1", mode = "3024x1964@120", position = "0x0", scale = 1 })\n')
        self.assertEqual(od.wanted_scale(), 2)                        # the user's own rule: not Omarchy's scale

    def test_fold_heals_omarchys_rule(self):
        self.lua.write_text(LUA_45 + RULE_45.format(1.6))
        with mock.patch("sys.stderr"):
            od.fold_scale_rule()
        self.assertEqual(self.lua.read_text(),
                         LUA_45.replace('local omarchy_monitor_scale = "auto"', "local omarchy_monitor_scale = 1.6"))
        before = self.lua.stat().st_mtime_ns
        od.fold_scale_rule()                                          # nothing more to do: no write
        self.assertEqual(self.lua.stat().st_mtime_ns, before)

    def test_fold_leaves_other_rules(self):
        for other in ('hl.monitor({ output = "Virtual-1", mode = "3024x1964@120", position = "auto", scale = 1.6 })\n',
                      'hl.monitor({ output = "Virtual-1", mode = "preferred", position = "auto", scale = 1.6 }) -- mine\n',
                      'hl.monitor({ output = "Virtual-2", mode = "preferred", position = "auto", scale = 1.6 })\n',
                      'hl.monitor({\n  output = "Virtual-1", mode = "preferred", position = "auto", scale = 1.6 })\n'):
            with self.subTest(other=other):
                self.lua.write_text(LUA_45 + other)
                od.fold_scale_rule()
                self.assertEqual(self.lua.read_text(), LUA_45 + other)
        own = 'hl.monitor({ output = "", mode = "preferred", position = "auto", scale = 2 })\n' + RULE_45.format(1.6)
        self.lua.write_text(own)                                      # no omarchy_monitor_scale: left alone
        od.fold_scale_rule()
        self.assertEqual(self.lua.read_text(), own)
        self.lua.unlink()
        od.fold_scale_rule()                                          # no file: nothing
        self.assertFalse(self.lua.exists())

    def test_secondary_choice_is_saved_without_changing_global_scale(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            config = pathlib.Path(d) / "displays.conf"
            self.lua.write_text("local omarchy_monitor_scale = 1.6\n")
            with mock.patch.object(od, "CONFIG", config):
                rc, pokes, calls = self.set_scale([(1920, 2160)], fullpanel=False,
                                                 focused="Virtual-2", value="1.25")
            self.assertEqual(rc, 0)
            self.assertEqual(calls, [[od.SYNC, "--once"]])
            self.assertEqual((config.parent / "scales/Virtual-2").read_text(), "1.25\n")
            self.assertEqual(self.lua.read_text(), "local omarchy_monitor_scale = 1.6\n")
            self.assertEqual(pokes, [])

    def test_secondary_clean_scale_above_last_preset(self):
        # Omarchy's panel can round its 4x preset up to a clean 5x.
        rc, _, calls = self.set_scale([(2940, 1915)], fullpanel=False,
                                      focused="Virtual-2", value="5")
        self.assertEqual(rc, 0)
        self.assertEqual(calls, [[od.SYNC, "--once"]])

    def test_secondary_named_rule_refuses_without_side_effects(self):
        original = 'local omarchy_monitor_scale = 1.6\nhl.monitor({ output = "Virtual-2", scale = 2 })\n'
        self.lua.write_text(original)
        folder = od.CONFIG.parent / "scales"
        folder.mkdir()
        saved = folder / "Virtual-2"
        saved.write_text("2\n")
        # Even a full-panel output must refuse before asking the Mac to resize.
        with mock.patch.object(od, "target_monitor", return_value={
                "name": "Virtual-2", "width": 1920, "height": 2160}), \
             mock.patch.object(od, "fullpanel_output", return_value="Virtual-2"), \
             mock.patch.object(od, "poke") as poke, \
             mock.patch.object(od.subprocess, "call") as call, \
             mock.patch("sys.stderr", new_callable=__import__("io").StringIO) as err:
            self.assertEqual(od.set_scale("1.25"), 2)
        call.assert_not_called()
        poke.assert_not_called()
        self.assertEqual(self.lua.read_text(), original)
        self.assertEqual(saved.read_text(), "2\n")
        self.assertIn("Virtual-2", err.getvalue())
        self.assertIn(str(self.lua), err.getvalue())
        self.assertIn("edit", err.getvalue().lower())

    def test_secondary_choice_is_its_clean_scale(self):
        # As the panel labels it: 1.25 on a 2940x1912 display is Omarchy's 1.333333.
        self.set_scale([(2940, 1912)], fullpanel=False, focused="Virtual-2", value="1.25")
        self.assertEqual((od.CONFIG.parent / "scales/Virtual-2").read_text(), "1.333333\n")

    def test_secondary_choices_are_independent(self):
        for output, value in (("Virtual-2", "1.25"), ("Virtual-3", "1.6"), ("Virtual-2", "2")):
            self.set_scale([(1920, 2160)], fullpanel=False, focused=output, value=value)
        self.assertEqual((od.CONFIG.parent / "scales/Virtual-2").read_text(), "2\n")
        self.assertEqual((od.CONFIG.parent / "scales/Virtual-3").read_text(), "1.6\n")

    def test_scale_usage(self):
        with mock.patch("sys.stderr"):
            self.assertEqual(od.set_scale("0.5"), 2)
            self.assertEqual(od.set_scale("big"), 2)

    # Omarchy 4.6's panel shows one display of its picker and sets each by name,
    # whichever has the focus: `scale SCALE OUTPUT`.
    def test_scale_for_the_output_named(self):
        self.lua.write_text(LUA_45)
        rc, pokes, calls = self.set_scale([(1920, 2160)], fullpanel=False, focused="Virtual-1",
                                          value="1.25", output="Virtual-2", others=("Virtual-2",))
        self.assertEqual((rc, pokes, calls), (0, [], [[od.SYNC, "--once"]]))
        self.assertEqual((od.CONFIG.parent / "scales/Virtual-2").read_text(), "1.25\n")
        self.assertEqual(self.lua.read_text(), LUA_45)               # not the focused Virtual-1's
        rc, pokes, calls = self.set_scale([(3024, 1968)], fullpanel=False, focused="Virtual-2",
                                          output="Virtual-1", others=("Virtual-1",))
        self.assertEqual((rc, calls), (0, [[od.SYNC, "--once"]]))
        self.assertIn("\nlocal omarchy_monitor_scale = 1.6\n", self.lua.read_text())
        self.assertEqual((od.CONFIG.parent / "scales/Virtual-2").read_text(), "1.25\n")

    def test_scale_for_the_output_named_in_fullpanel(self):
        # The Mac's size for the output named, not for the focused one.
        self.lua.write_text(LUA_45)
        rc, pokes, calls = self.set_scale([(2940, 1912), (2944, 1912)], focused="Virtual-2",
                                          output="Virtual-1", others=("Virtual-1",))
        self.assertEqual((rc, pokes, calls), (0, [b"scale 1.6\n"], [[od.SYNC, "--once"]]))
        self.assertIn("\nlocal omarchy_monitor_scale = 1.6\n", self.lua.read_text())

    def test_scale_for_an_output_not_there(self):
        self.lua.write_text(LUA_45)
        rc, pokes, calls = self.set_scale([(3024, 1968)], output="Virtual-3")
        self.assertEqual((rc, pokes, calls), (2, [], []))
        self.assertEqual(self.lua.read_text(), LUA_45)

    def test_scale_for_another_output_named_is_omarchys(self):
        # Not a VM output, or the user's own rule for Virtual-1: Omarchy's command for
        # that output (Omarchy 4.5's takes no --monitor).
        rc, pokes, calls = self.set_scale([(3840, 2160)], fullpanel=False, focused="DP-1", output="DP-1")
        self.assertEqual((rc, calls), (0, [["omarchy-hyprland-monitor-scaling", "1.6"]]))
        # It sets only the focused output: another one named is refused, not the focused one set.
        rc, pokes, calls = self.set_scale([(3840, 2160)], fullpanel=False, output="DP-1", others=("DP-1",))
        self.assertEqual((rc, calls), (2, []))
        own = 'hl.monitor({ output = "Virtual-1", mode = "3024x1964@120", position = "0x0", scale = 1 })\n'
        self.lua.write_text(LUA_45 + own)
        rc, pokes, calls = self.set_scale([(3024, 1968)], fullpanel=False, focused="Virtual-2",
                                          output="Virtual-1", others=("Virtual-1",))
        self.assertEqual((rc, calls), (2, []))
        self.per_monitor.stop()
        with mock.patch.object(od, "omarchy_saves_per_monitor", return_value=True):
            rc, pokes, calls = self.set_scale([(3840, 2160)], fullpanel=False, output="DP-1", others=("DP-1",))
            self.assertEqual(calls, [["omarchy-hyprland-monitor-scaling", "--monitor", "DP-1", "1.6"]])
            own = 'hl.monitor({ output = "Virtual-1", mode = "3024x1964@120", position = "0x0", scale = 1 })\n'
            self.lua.write_text(LUA_46 + own)
            rc, pokes, calls = self.set_scale([(3024, 1968)], fullpanel=False, focused="Virtual-2",
                                              output="Virtual-1", others=("Virtual-1",))
            self.assertEqual(calls, [["omarchy-hyprland-monitor-scaling", "--monitor", "Virtual-1", "1.6"]])

    def test_main_scale_on_omarchy_46(self):
        # Omarchy 4.6 saves each monitor's scale itself and sets GDK_SCALE from it, at
        # once and at every load: Virtual-1's goes in through its persist command,
        # whatever monitors.lua holds (its update keeps a local of OmacVM's), never its
        # scale command (which fixes the output's mode); display-sync reads it first,
        # and the Mac gets it (#355).
        self.per_monitor.stop()
        persist = ["omarchy-hyprland-monitor-persist", "Virtual-1"]
        with mock.patch.object(od, "omarchy_saves_per_monitor", return_value=True):
            for lua in (LUA_46, LUA_45.replace('"auto"', "2")):
                self.lua.write_text(lua)
                rc, pokes, calls = self.set_scale([(2940, 1840)], fullpanel=False, output="Virtual-1")
                self.assertEqual((rc, calls), (0, [persist + ["1.666667"], [od.SYNC, "--once"]]))
                self.assertEqual(pokes, [b"scale 1.666667\n"])       # Omarchy's clean value for the size
                self.assertEqual(self.lua.read_text(), lua)
            rc, pokes, calls = self.set_scale([(2940, 1912), (2944, 1912)], output="Virtual-1")
            self.assertEqual((rc, calls), (0, [persist + ["1.6"], [od.SYNC, "--once"]]))
            with mock.patch.object(od.subprocess, "call", return_value=1) as call, \
                 mock.patch.object(od, "poke") as poke, mock.patch("sys.stderr"):
                self.assertEqual(od.set_main_scale(1.6, {"width": 2944, "height": 1912}), 1)
            call.assert_called_once_with(persist + ["1.6"])         # not saved: nothing applied
            poke.assert_not_called()
            # Omarchy's saved choices off in monitors.lua: its command, whose change lasts until a reload.
            self.lua.write_text(LUA_46 + "omarchy_monitor_panel_settings = false\n")
            rc, pokes, calls = self.set_scale([(3024, 1968)], fullpanel=False, output="Virtual-1")
            self.assertEqual(calls, [["omarchy-hyprland-monitor-scaling", "--monitor", "Virtual-1", "1.6"]])
        # Omarchy before 4.6 without the local (the user's own file): Omarchy's command, as before.
        self.lua.write_text(LUA_46)
        rc, pokes, calls = self.set_scale([(3024, 1968)], fullpanel=False)
        self.assertEqual(calls, [["omarchy-hyprland-monitor-scaling", "1.6"]])

    def saved(self, text):
        """Omarchy 4.6's state file, written as its persist command does (a new file)."""
        self.omarchy.parent.mkdir(parents=True, exist_ok=True)
        new = self.omarchy.with_name("settings.new")
        new.write_text(text)
        new.replace(self.omarchy)

    def identity(self, name):
        """omarchy-hyprland-monitor-identity's answer."""
        return mock.patch.object(od.subprocess, "run", return_value=od.subprocess.CompletedProcess(
            [], 0, stdout=f"{name}\n"))

    def test_wanted_scale_reads_omarchys_saved_first(self):
        # One line per monitor: mode, position, scale, transform (lines from before
        # rotation lack it), the monitor's identity last.
        self.lua.write_text("local omarchy_monitor_scale = 2\n")
        self.saved("\t\t1.25\t\tQEMU Virtual-1\n2560x1440@60\t0x0\t3\t0\tDell U2723QE\n")
        with self.identity("QEMU Virtual-1") as run:
            self.assertEqual(od.wanted_scale(), 1.25)                 # as display-sync reads it
            self.assertEqual(od.wanted_scale(), 1.25)
            self.saved("3024x1964\t0x0\t4\tQEMU Virtual-1\n")
            self.assertEqual(od.wanted_scale(), 4)                    # the new file
            self.saved("3024x1964\t0x0\t4.083333\tQEMU Virtual-1\n")
            self.assertIsNone(od.wanted_scale())                      # Omarchy's clean 4x: not for QEMU
            self.saved("\t\t2.5\t\tDell U2723QE\n")
            self.assertEqual(od.wanted_scale(), 2)                    # another monitor's only: the local
        self.omarchy.unlink()
        with self.identity("QEMU Virtual-1") as run:
            self.assertEqual(od.wanted_scale(), 2)
        run.assert_not_called()                                       # no file: nobody asked

    def test_omarchys_saved_scale_as_omarchy_reads_it(self):
        # The last line of the monitor counts (a scale that is not a number: none), a
        # line with an empty identity or more fields than Omarchy's is no monitor's.
        self.lua.write_text("local omarchy_monitor_scale = 2\n")
        for text, scale in (("\t\tx\t\tQEMU Virtual-1\n\t\t1.25\t\tQEMU Virtual-1\n", 1.25),
                            ("\t\t1.25\t\tQEMU Virtual-1\n\t\t\t\tQEMU Virtual-1\n", 2),
                            ("\t\t1.25\t\t\n", 2),
                            ("\t\t1.25\t\t\tQEMU Virtual-1\n", 2),
                            ("\t\tnan\t\tQEMU Virtual-1\n", None)):
            with self.subTest(text=text), self.identity("QEMU Virtual-1"):
                self.saved(text)
                self.assertEqual(od.wanted_scale(), scale)
        with self.identity(""):
            self.assertIsNone(od.wanted_scale())                      # no identity: nothing matched

    def test_omarchys_saved_scale_after_a_failed_lookup(self):
        # Asked before Hyprland is up the identity fails: nothing of that is kept, the
        # next look finds the saved scale.
        self.saved("\t\t1.25\t\tQEMU Virtual-1\n")
        with mock.patch.object(od.subprocess, "run", side_effect=od.subprocess.CalledProcessError(1, "x")):
            self.assertIsNone(od.wanted_scale())
        with self.identity("QEMU Virtual-1") as run:
            self.assertEqual(od.wanted_scale(), 1.25)
            self.assertEqual(od.wanted_scale(), 1.25)
        self.assertEqual(run.call_count, 2)                           # the identity each time, the file once

    def test_omarchys_saved_scale_off_in_monitors_lua(self):
        # omarchy_monitor_panel_settings = false: Omarchy leaves its saved choices out.
        self.saved("\t\t1.25\t\tQEMU Virtual-1\n")
        for lua, scale in (("local omarchy_monitor_scale = 2\nomarchy_monitor_panel_settings = false\n", 2),
                           ("local omarchy_monitor_scale = 2\n_G.omarchy_monitor_panel_settings = false -- mine\n", 2),
                           ("local omarchy_monitor_scale = 2\n-- omarchy_monitor_panel_settings = false\n", 1.25),
                           ("omarchy_monitor_panel_settings = true\n", 1.25)):
            with self.subTest(lua=lua), self.identity("QEMU Virtual-1"):
                self.lua.write_text(lua)
                self.assertEqual(od.wanted_scale(), scale)

    def test_fold_on_omarchy_46(self):
        # A 4.5 VM updated to 4.6: the default local gone, Omarchy 4.5's rules for
        # Virtual-1 left. The last one's scale is Omarchy's saved scale for Virtual-1,
        # unless it has one, and the rules go.
        self.per_monitor.stop()
        lua = LUA_46 + RULE_45.format(1.25) + RULE_45.format(1.6)
        persist = ["omarchy-hyprland-monitor-persist", "Virtual-1", "1.6"]
        saves = lambda argv: self.saved("\t\t" + argv[2] + "\t\tQEMU Virtual-1\n") or 0
        with mock.patch.object(od, "omarchy_saves_per_monitor", return_value=True), \
             mock.patch.object(od.subprocess, "call", side_effect=saves) as call, \
             self.identity("QEMU Virtual-1"), mock.patch("sys.stderr"):
            self.lua.write_text(lua)
            od.fold_scale_rule()
            call.assert_called_once_with(persist)
            self.assertEqual(self.lua.read_text(), LUA_46)
            self.assertEqual(od.wanted_scale(), 1.6)
            self.lua.write_text(lua)
            self.saved("\t\t2\t\tQEMU Virtual-1\n")
            call.reset_mock()
            od.fold_scale_rule()
            call.assert_not_called()                                  # Omarchy's own stays
            self.assertEqual(self.lua.read_text(), LUA_46)
            # Not saved after all (its persist command ends well without writing): the rules stay.
            for code in (1, 0):
                self.omarchy.unlink(missing_ok=True)
                self.lua.write_text(lua)
                call.side_effect, call.return_value = None, code
                od.fold_scale_rule()
                self.assertEqual(self.lua.read_text(), lua)
            # The user's own rule for Virtual-1, or Omarchy's saved choices off: monitors.lua as it is.
            call.reset_mock()
            for text in (lua + 'hl.monitor({ output = "Virtual-1", mode = "3024x1964@120", position = "0x0", scale = 1 })\n',
                         lua + "omarchy_monitor_panel_settings = false\n"):
                self.lua.write_text(text)
                od.fold_scale_rule()
                self.assertEqual(self.lua.read_text(), text)
            call.assert_not_called()
        # Omarchy's saved scale not readable now (the identity, before Hyprland is up): the rules stay.
        self.saved("\t\t2\t\tDell U2723QE\n")
        self.lua.write_text(lua)
        with mock.patch.object(od, "omarchy_saves_per_monitor", return_value=True), \
             mock.patch.object(od.subprocess, "run", side_effect=OSError("no hyprctl")), \
             mock.patch.object(od.subprocess, "call") as call, mock.patch("sys.stderr"):
            od.fold_scale_rule()
        call.assert_not_called()
        self.assertEqual(self.lua.read_text(), lua)

    def test_scale_command_line(self):
        with mock.patch.object(od, "set_scale", return_value=0) as set_scale:
            self.assertEqual(od.main(["omacvm-displays", "scale", "1.6"]), 0)
            self.assertEqual(od.main(["omacvm-displays", "scale", "1.6", "Virtual-2"]), 0)
        self.assertEqual(set_scale.call_args_list, [mock.call("1.6", output=None),
                                                    mock.call("1.6", output="Virtual-2")])


def client(ws, fs=2, address="0x1", **extra):
    c = {"address": address, "workspace": {"id": ws}, "fullscreen": fs, "mapped": True, "hidden": False}
    c.update(extra)
    return c


class FullScreenOn(unittest.TestCase):
    """Which windows make Virtual-1 go PQ (HDR only in full screen)."""

    MONS = [mon("Virtual-1", 0, 0, 3024, 1964, activeWorkspace={"id": 1}, specialWorkspace={"id": 0}),
            mon("Virtual-2", 1512, 0, 3840, 2160, activeWorkspace={"id": 5}),
            mon("NOTCH", 0, -33, 3024, 66, activeWorkspace={"id": 9})]

    def test_full_screen_counts_maximised_does_not(self):
        self.assertTrue(od.full_screen_on([client(1)], self.MONS))
        self.assertTrue(od.full_screen_on([client(1, fs=3)], self.MONS))
        self.assertFalse(od.full_screen_on([client(1, fs=1)], self.MONS))
        self.assertFalse(od.full_screen_on([client(1, fs=0)], self.MONS))
        self.assertFalse(od.full_screen_on([client(1, fs=True)], self.MONS))

    def test_only_what_virtual_1_shows(self):
        self.assertFalse(od.full_screen_on([client(5), client(9), client(2)], self.MONS))
        mons = [dict(self.MONS[0], specialWorkspace={"id": -98})] + self.MONS[1:]
        self.assertTrue(od.full_screen_on([client(-98)], mons))

    def test_hidden_or_unmapped_does_not_count(self):
        self.assertFalse(od.full_screen_on([client(1, hidden=True), client(1, mapped=False)], self.MONS))

    def test_no_answer(self):
        self.assertIsNone(od.full_screen_on(None, self.MONS))
        self.assertIsNone(od.full_screen_on([client(1)], {"error": 1}))
        self.assertFalse(od.full_screen_on(["x", {"workspace": "1"}], self.MONS))


class HdrAsked(unittest.TestCase):
    def layout(self, **v1):
        return {"layout": [{"output": "Virtual-2"}, dict({"output": "Virtual-1"}, **v1)]}

    def test_asked(self):
        self.assertTrue(od.hdr_asked(self.layout(edr=4.2, hdr_follow=True)))
        self.assertTrue(od.hdr_asked(self.layout(edr=1, hdr_follow=True)))

    def test_not_asked(self):
        for v1 in ({"edr": 4}, {"edr": 4, "hdr_follow": False}, {"edr": 4, "hdr_follow": 1},
                   {"edr": 0, "hdr_follow": True}, {"edr": True, "hdr_follow": True},
                   {"edr": "4", "hdr_follow": True}, {"hdr_follow": True}):
            self.assertFalse(od.hdr_asked(self.layout(**v1)), v1)
        self.assertFalse(od.hdr_asked({"layout": "x"}))
        self.assertFalse(od.hdr_asked({}))


class HdrDecline(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.lua = self.tmp / "monitors.lua"
        self.lua.write_text('hl.monitor({ output = "Virtual-1", mode = "preferred", position = "auto", scale = 2 })\n')

    def test_stock_omarchy_is_fine(self):
        self.assertIsNone(od.hdr_decline(lambda n: 0, self.lua))
        self.assertIsNone(od.hdr_decline(lambda n: None, self.lua))     # an option Hyprland lacks
        self.assertIsNone(od.hdr_decline(lambda n: 0, self.tmp / "none.lua"))

    def test_reasons(self):
        for name in ("render:cm_auto_hdr", "render:direct_scanout", "quirks:prefer_hdr"):
            why = od.hdr_decline(lambda n, name=name: 2 if n == name else 0, self.lua)
            self.assertIn(name, why)
        self.lua.write_text('hl.monitor({ output = "Virtual-1", bitdepth = 10 })\n')
        self.assertIn("own rule", od.hdr_decline(lambda n: 0, self.lua))


class FakeRun:
    """A started omacvm-display-sync --hdr: done when the test says so."""

    def __init__(self, test):
        self.test = test
        self.code = None
        self.killed = False

    def poll(self):
        return self.code

    def kill(self):
        self.killed = True
        self.code = -9

    def wait(self, timeout=None):
        return self.code


class HdrFollowTest(unittest.TestCase):
    """HDR only in full screen: the agent's side (the state written, the runs)."""

    ASK = {"layout": [{"output": "Virtual-1", "edr": 4, "hdr_follow": True}]}
    OFF = {"layout": [{"output": "Virtual-1", "edr": 4}]}

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.path = self.tmp / "display-sync/hdr-follow"
        self.now = [100.0]
        self.full = False
        self.looks = 0
        self.why = None
        self.runs = []
        self.written = []

        def look():
            self.looks += 1
            return self.full

        def start():
            r = FakeRun(self)
            self.runs.append(r)
            return r
        self.f = od.HdrFollow(path=self.path, look=look, decline=lambda: self.why, start=start,
                              clock=lambda: self.now[0])
        orig = self.f.write
        def write(state):
            self.written.append((round(self.now[0] - 100.0, 2), state))
            orig(state)
        self.f.write = write

    def finish(self, code=0):
        for r in self.runs:
            if r.code is None:
                r.code = code

    def run_for(self, seconds, step=0.05, finish=True):
        end = self.now[0] + seconds
        while self.now[0] < end - 1e-9:
            self.now[0] += step
            if finish:
                self.finish()
            self.f.tick()

    def event(self, data=b"fullscreen>>1\n"):
        self.f.events(data)
        self.f.tick()

    def states(self):
        return [s for _, s in self.written]

    def test_not_asked_writes_nothing(self):
        self.f.layout(self.OFF)
        self.event()
        self.run_for(10)
        self.assertEqual(self.written, [])
        self.assertEqual(self.runs, [])
        self.assertFalse(self.path.exists())
        self.assertEqual(self.looks, 0)

    def test_sdr_until_full_screen(self):
        self.f.layout(self.ASK)
        self.f.tick()
        self.assertEqual(self.states(), ["sdr"])
        self.assertEqual(self.path.read_text(), "sdr\n")
        self.assertEqual(len(self.runs), 1)
        self.run_for(2)
        self.full = True
        self.event()
        self.assertEqual(self.states(), ["sdr", "pq"])           # at once
        self.full = False
        self.event(b"fullscreen>>0\n")
        self.run_for(1.9)
        self.assertEqual(self.states(), ["sdr", "pq"])           # not before 2 s
        self.run_for(0.2)
        self.assertEqual(self.states(), ["sdr", "pq", "sdr"])
        self.assertEqual(len(self.runs), 3)

    def test_back_in_full_screen_before_the_exit(self):
        self.f.layout(self.ASK)
        self.f.tick()
        self.run_for(2)
        self.full = True
        self.event()
        self.full = False
        self.event(b"fullscreen>>0\n")
        self.run_for(1)
        self.full = True                                       # a workspace switch through it
        self.event(b"workspace>>3\n")
        self.run_for(5)
        self.assertEqual(self.states(), ["sdr", "pq"])

    def test_never_two_switches_within_the_gap(self):
        self.f.layout(self.ASK)
        self.f.tick()                                          # sdr at 0
        self.finish()
        self.full = True
        self.event()                                           # wants pq at once
        self.assertEqual(self.states(), ["sdr"])
        self.assertAlmostEqual(self.f.due_at(), 100.0 + od.HDR_GAP)
        self.run_for(od.HDR_GAP + 0.1)
        self.assertEqual(self.written[-1][1], "pq")
        self.assertAlmostEqual(self.written[-1][0], od.HDR_GAP, delta=0.06)

    def test_ping_pong_is_paced(self):
        self.f.layout(self.ASK)
        self.f.tick()
        for i in range(100):                                   # in and out every 0.1 s for 10 s
            self.full = i % 2 == 0
            self.f.events(b"fullscreen>>%d\n" % self.full)
            self.run_for(0.1)
        times = [t for t, _ in self.written]
        self.assertTrue(all(b - a >= od.HDR_GAP - 1e-6 for a, b in zip(times, times[1:])), times)
        self.assertLessEqual(len(times), 10 / od.HDR_GAP + 2)

    def test_one_run_at_a_time_the_newest_state_last(self):
        self.f.layout(self.ASK)
        self.f.tick()
        self.run_for(2, finish=False)                          # the first run hangs a while
        self.full = True
        self.event()
        self.assertEqual(len(self.runs), 1)                    # waits for it
        self.assertEqual(self.path.read_text(), "pq\n")        # the newest state is in the file
        self.finish()
        self.f.tick()
        self.assertEqual(len(self.runs), 2)                    # then one more run reads it

    def test_a_hung_run_is_stopped(self):
        self.f.layout(self.ASK)
        self.f.tick()
        self.run_for(od.HDR_RUN + 1, step=0.5, finish=False)
        self.assertTrue(self.runs[0].killed)
        self.assertIsNone(self.f.run)

    def test_refused_8_bit_rule_declines(self):
        self.f.layout(self.ASK)
        self.f.tick()
        self.finish(3)
        self.run_for(2)                                        # (the gap: QEMU's one depth a second)
        self.assertEqual(self.states(), ["sdr", "declined: Hyprland refused the 8-bit rule"])
        self.assertEqual(len(self.runs), 2)                    # the PQ rule back
        self.full = True
        self.event()
        self.run_for(5)
        self.assertEqual(len(self.written), 2)

    def test_declined_by_options_never_looks(self):
        self.why = "Hyprland's render:cm_auto_hdr is on"
        self.f.layout(self.ASK)
        self.f.tick()
        self.event()
        self.run_for(3)
        self.assertEqual(self.states(), ["declined: Hyprland's render:cm_auto_hdr is on"])
        self.assertEqual(self.looks, 0)
        # a config reload that sets it back: looked at again
        self.why = None
        self.event(b"configreloaded>>\n")
        self.run_for(2)
        self.assertEqual(self.states()[-1], "sdr")

    def test_switch_off_goes_back(self):
        self.f.layout(self.ASK)
        self.f.tick()
        self.run_for(2)
        self.f.layout(self.OFF)
        self.f.tick()
        self.assertEqual(self.states(), ["sdr", "off"])
        self.assertEqual(len(self.runs), 2)
        self.event()
        self.run_for(5)
        self.assertEqual(len(self.runs), 2)

    def test_idle_has_nothing_due(self):
        self.assertIsNone(self.f.due_at())
        self.f.layout(self.ASK)
        self.f.tick()
        self.run_for(3)
        self.assertIsNone(self.f.due_at())                     # no wake-up on an idle desktop
        self.f.events(b"activewindow>>a,b\n")                  # not one of its events
        self.assertIsNone(self.f.due_at())
        self.f.events(b"fullscreen>>1\n")
        self.assertEqual(self.f.due_at(), self.now[0])

    def test_unknown_full_screen_changes_nothing(self):
        self.full = None
        self.f.layout(self.ASK)
        self.f.tick()
        self.assertEqual(self.written, [])


class AgentHdr(unittest.TestCase):
    """The agent hands the layout and Hyprland's events to the follower."""

    def test_layout_and_events_reach_it(self):
        a = od.Agent.__new__(od.Agent)
        a.hdr = mock.Mock()
        a.pause = mock.Mock()
        a.pause.busy.return_value = False
        a.layout_changed = mock.Mock()
        a.soon = mock.Mock()
        a.watch_shell = mock.Mock()
        msg = {"layout": [{"output": "Virtual-1", "edr": 4, "hdr_follow": True}]}
        with mock.patch.object(od, "write_state"), mock.patch.object(od, "run_sync"):
            a.on_line(json.dumps(msg).encode())
        a.hdr.layout.assert_called_once_with(msg)
        a.on_events(b"fullscreen>>1\n")
        a.hdr.events.assert_called_once_with(b"fullscreen>>1\n")


if __name__ == "__main__":
    unittest.main()
