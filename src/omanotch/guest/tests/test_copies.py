#!/usr/bin/env python3
"""Omanotch's copies of Omarchy's bar and background follow Omarchy's updates
(guest/copies.py), offline: Omarchy's plugins are folders made from
src/tests/omarchy-shell (omarchy-mac's shell and upstream's newer one), the
shell's restart is a stand-in.

    python3 src/omanotch/guest/tests/test_copies.py
"""
import difflib
import importlib.util
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[4]
GUEST = ROOT / "src/omanotch/guest"
SHELLS = ROOT / "src/tests/omarchy-shell"
MAC, UPSTREAM = "omarchy-mac-ba546a61", "omarchy-a06ec133"
UP45 = "omarchy-ac2690cd"   # Omarchy 4.5.0
UP46 = "omarchy-1b37ae97"   # Omarchy 4.6.0
USER = "tester"
PIN = "import QtQuick 6.11 // omacvm #376: QtQuick's own Color (Qt 6.12) would hide Omarchy's"

MANIFESTS = {
    "bar": {"schemaVersion": 1, "id": "omarchy.bar", "name": "Bar", "version": "1.0.0", "author": "Omarchy",
            "description": "Status bar with widgets", "kinds": ["bar"], "entryPoints": {"bar": "Bar.qml"}},
    "background": {"schemaVersion": 1, "id": "omarchy.background", "name": "Background", "version": "1.0.0",
                   "author": "Omarchy", "description": "Desktop background renderer", "kinds": ["service"],
                   "entryPoints": {"service": "Background.qml"}},
}


class Copies(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.home = self.tmp / "home"
        self.omarchy = self.tmp / "omarchy"
        (self.home / ".config/omarchy/plugins").mkdir(parents=True)
        self.env = dict(os.environ)
        os.environ.update(HOME=str(self.home), USER=USER, OMARCHY_PATH=str(self.omarchy),
                          XDG_CONFIG_HOME=str(self.home / ".config"), XDG_STATE_HOME=str(self.home / ".local/state"),
                          XDG_RUNTIME_DIR=str(self.tmp / "run"))
        # copies.py with its patchers, as installed (~/.local/lib/omanotch).
        self.lib = self.tmp / "lib"
        for f in ("copies.py", "bar/apply-patch.py", "bar/workspaces-patch.py", "background/apply-patch.py"):
            (self.lib / f).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(GUEST / f, self.lib / f)
        self.load()
        self.restarts = 0
        self.refuse = {}     # what the stand-in shell refuses to load: copy name -> error
        self.locked = False
        self.clone_fails = ""
        self.ran, self.notes, self.must_answer, self.in_use, self.stock_bar = [], [], [], {}, True
        self.shell("bar", MAC)
        self.shell("background", MAC)

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.env)
        shutil.rmtree(self.tmp)

    def load(self):
        spec = importlib.util.spec_from_file_location("copies", self.lib / "copies.py")
        self.m = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.m)
        m = self.m

        def restart(copies, must_answer=()):
            self.restarts += 1
            self.must_answer.append(set(must_answer))
            if self.refuse == m.LATER:
                return m.LATER
            return {c.name: self.refuse[c.name] for c in copies if c.name in self.refuse}

        def run(cmd, timeout=30, errors=False):
            self.ran.append(list(cmd))
            if cmd[:1] == ["omarchy-plugin-clone"]:
                if self.clone_fails:   # as omarchy-plugin-clone's fail(): stdout empty, the reason on stderr
                    return 1, self.clone_fails if errors else ""
                return self.clone(cmd[1]), ""
            if cmd[:1] == ["omarchy-plugin-enable"]:
                # Omarchy's switch: a built-in one takes its copy's place (shell.json).
                self.in_use[cmd[1].split(".", 1)[1]] = cmd[1]
                return 0, "ok"
            if cmd[:2] == ["hyprctl", "layers"]:
                return 0, '{"Virtual-1": {"levels": {"2": [{"namespace": "omarchy-bar"}]}}}' if self.stock_bar else "{}"
            return 1, ""
        m.print = lambda *a, **k: None   # its one line per copy
        m.restart_and_check = restart
        self.real_session_locked = m.session_locked
        m.session_locked = lambda wait=0: self.locked
        m.recolor = lambda c: None
        m.run = run
        m.which = lambda name: "/usr/bin/" + name if name == "omarchy-plugin-enable" else None
        m.notify = lambda title, body: self.notes.append((title, body))
        m.time.sleep = lambda s: None

    # ---- Omarchy's side ----
    def shell(self, name, which, change=None):
        """Omarchy's plugin `name` as in that shell (an update replaces it)."""
        d = self.omarchy / "shell/plugins" / name
        if d.exists():
            shutil.rmtree(d)
        shutil.copytree(SHELLS / which / "shell/plugins" / name, d)
        (d / "manifest.json").write_text(json.dumps(MANIFESTS[name], indent=2) + "\n")
        (d / "README.md").write_text(f"Omarchy's {name} ({which})\n")
        if change:
            change(d)
        # Its Ui types and bar API (only Omarchy 4.5 and 4.6's are here).
        ui = self.omarchy / "shell/Ui"
        shutil.rmtree(ui, ignore_errors=True)
        if (SHELLS / which / "shell/Ui/qmldir").exists():
            ui.mkdir(parents=True)
            for f in ("qmldir", "PluginBarApi.qml"):
                shutil.copy(SHELLS / which / "shell/Ui" / f, ui / f)

    def clone(self, source):
        """omarchy plugin clone: the folder, and jq's manifest."""
        name = source.split(".", 1)[1]
        target = self.plugins / f"{USER}.{name}"
        shutil.copytree(self.omarchy / "shell/plugins" / name, target)
        m = json.loads((target / "manifest.json").read_text())
        m.update(id=f"{USER}.{name}", name=f"My {m['name']}", omarchy={"clonedFrom": source})
        (target / "manifest.json").write_text(json.dumps(m, indent=2, separators=(",", ": ")) + "\n")
        return 0

    @property
    def plugins(self):
        return self.home / ".config/omarchy/plugins"

    def copy(self, name="bar"):
        return self.plugins / f"{USER}.{name}"

    def entry(self, name="bar"):
        return self.copy(name) / ("Bar.qml" if name == "bar" else "Background.qml")

    def files(self, top):
        return {str(p.relative_to(top)): p.read_bytes() for p in sorted(top.rglob("*")) if p.is_file()}

    def follow(self, install=False):
        return self.m.follow(install=install)

    def state(self, name="bar"):
        return json.loads((self.home / ".local/state/omanotch/copies" / name / "state.json").read_text())

    def check(self):
        return {name: (st, d) for st, name, d in self.m.check_lines()}

    def patched(self, name, which):
        c = next(c for c in self.m.COPIES if c.name == name)
        entry = SHELLS / which / "shell/plugins" / name / c.entry
        return self.m.patch_text(c, entry.read_bytes())

    # ---- edits ----
    def quiet_line(self, a, b):
        """A line in the middle of a long stretch both texts share."""
        al, bl = a.decode().splitlines(True), b.decode().splitlines(True)
        best = max((blk for blk in difflib.SequenceMatcher(None, al, bl, autojunk=False).get_matching_blocks()),
                   key=lambda blk: blk.size)
        self.assertGreater(best.size, 20)
        mid = best.a + best.size // 2
        # One that is there once, also as part of a longer line (the edit
        # finds it by text), away from the block's ends.
        text = "".join(al)
        return next(al[i] for i in sorted(range(best.a + 5, best.a + best.size - 5), key=lambda i: abs(i - mid))
                    if text.count(al[i]) == 1 and al[i].strip())

    def changed_line(self, a, b):
        """A line of a that b changes."""
        al, bl = a.decode().splitlines(True), b.decode().splitlines(True)
        for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, al, bl, autojunk=False).get_opcodes():
            if tag == "replace" and al[i1].strip():
                return al[i1]
        self.fail("no changed line")

    def edit(self, path, old, new):
        text = path.read_text()
        self.assertEqual(text.count(old), 1, old)
        path.write_text(text.replace(old, new))

    # ---- tests ----
    def test_install_makes_and_patches_both_copies(self):
        for which in (MAC, UPSTREAM, UP45):
            with self.subTest(which):
                for name in ("bar", "background"):
                    if self.copy(name).exists():
                        shutil.rmtree(self.copy(name))
                    self.shell(name, which)
                shutil.rmtree(self.home / ".local/state", ignore_errors=True)
                self.assertEqual(self.follow(install=True), 0)
                for name in ("bar", "background"):
                    self.assertEqual(self.entry(name).read_bytes(), self.patched(name, which))
                    backup = self.entry(name).with_name(self.entry(name).name + ".before-notchbar")
                    self.assertEqual(backup.read_bytes(), (SHELLS / which / "shell/plugins" / name / self.entry(name).name).read_bytes())
                    self.assertEqual(self.state(name)["result"], "current")
                    self.assertEqual(self.check()[f"{name} copy"][0], "ok")
                # 4.5's workspaces widget: the NOTCH copy shows the built-in display's.
                ws = self.copy() / "widgets/Workspaces.qml"
                self.assertEqual(ws.exists(), which == UP45)
                if which == UP45:
                    self.assertIn("// omarchy-notch-bar: the copy on Omanotch's hidden NOTCH output shows", ws.read_text())
                n = self.restarts
                self.assertEqual(self.follow(), 0)
                self.assertEqual(self.restarts, n, "nothing changed: no restart")

    def test_unchanged_copy_follows_an_update(self):
        # Also the move of a 4.0 VM to Omarchy 4.5 (OmacVM.app's Move to Omarchy 4.5)
        # and Omarchy's update from 4.5 to 4.6.
        for old, new in ((MAC, UPSTREAM), (UPSTREAM, MAC), (MAC, UP45), (UPSTREAM, UP45), (UP45, UP46)):
            with self.subTest(f"{old} -> {new}"):
                self.reset(old)
                self.follow(install=True)
                n = self.restarts
                self.shell("bar", new)
                self.shell("background", new)
                self.assertEqual(self.follow(), 0)
                self.assertEqual(self.restarts, n + 1, "one restart for both copies")
                for name in ("bar", "background"):
                    self.assertEqual(self.entry(name).read_bytes(), self.patched(name, new))
                    self.assertEqual(self.state(name)["edits"], [])
                self.assertEqual((self.copy() / "widgets/Indicators.qml").read_bytes(),
                                 (SHELLS / new / "shell/plugins/bar/widgets/Indicators.qml").read_bytes())
                self.assertEqual((self.copy() / "README.md").read_text(), f"Omarchy's bar ({new})\n")
                self.assertEqual(json.loads((self.copy() / "manifest.json").read_text())["id"], f"{USER}.bar")

    def reset(self, which):
        for name in ("bar", "background"):
            if self.copy(name).exists():
                shutil.rmtree(self.copy(name))
            self.shell(name, which)
        shutil.rmtree(self.home / ".local/state", ignore_errors=True)

    def test_your_edits_stay_through_the_move_to_45(self):
        # A 4.0 VM's copy with an edit in the patch's own part (the same in
        # both forms): Omarchy 4.5's bar with the patch, and the edit.
        self.follow(install=True)
        mine = self.quiet_line(self.patched("bar", MAC), self.patched("bar", UP45))
        self.edit(self.entry(), mine, mine + "  // mine: stays\n")
        self.shell("bar", UP45)
        self.shell("background", UP45)
        self.assertEqual(self.follow(), 0)
        text = self.entry().read_text()
        self.assertEqual(text.replace(mine + "  // mine: stays\n", mine), self.patched("bar", UP45).decode())
        self.assertEqual(self.check()["bar copy"][0], "ok")
        self.assertEqual(self.entry("background").read_bytes(), self.patched("background", UP45))
        self.assertIn("notchParkedScreen", (self.copy() / "widgets/Workspaces.qml").read_text())
        # ... and the bar's NOTCH surface loads that widget (#760).
        self.assertEqual(text.count("pool ? pool.notchRole : \"\", root.notchWorkspacesComponent, firstParty)"), 1)
        self.assertNotIn("NOTCH workspaces", self.check())

    def test_your_edits_stay_through_the_update_to_46(self):
        # A 4.5 copy with an edit in the patch's own part: Omarchy 4.6's bar
        # with the patch, and the edit (#877: no ScreenMoveRemap there).
        self.reset(UP45)
        self.follow(install=True)
        mine = self.quiet_line(self.patched("bar", UP45), self.patched("bar", UP46))
        self.edit(self.entry(), mine, mine + "  // mine: stays\n")
        self.shell("bar", UP46)
        self.shell("background", UP46)
        self.assertEqual(self.follow(), 0)
        text = self.entry().read_text()
        self.assertEqual(text.replace(mine + "  // mine: stays\n", mine), self.patched("bar", UP46).decode())
        self.assertNotIn("ScreenMoveRemap", text)
        self.assertEqual(self.check()["bar copy"][0], "ok")
        self.assertEqual(self.entry("background").read_bytes(), self.patched("background", UP46))
        self.assertIn("notchParkedScreen", (self.copy() / "widgets/Workspaces.qml").read_text())
        self.assertNotIn("NOTCH workspaces", self.check())

    def test_your_edits_stay_when_they_merge(self):
        self.follow(install=True)
        mine = self.quiet_line(self.patched("bar", MAC), self.patched("bar", UPSTREAM))
        self.edit(self.entry(), mine, mine + "  // mine: stays\n")
        widget = self.copy() / "widgets/Mine.qml"
        widget.write_text("Item {}\n")
        readme = self.copy() / "README.md"
        readme.write_text(readme.read_text() + "my notes\n")   # Omarchy's update leaves it as it was
        self.shell("bar", UPSTREAM, change=lambda d: (d / "README.md").write_text("Omarchy's bar (mac)\n".replace("(mac)", f"({MAC})")))
        self.assertEqual(self.follow(), 0)
        text = self.entry().read_text()
        self.assertIn("// mine: stays", text)
        # Everything else is Omarchy's new bar with the patch.
        self.assertEqual(text.replace(mine + "  // mine: stays\n", mine), self.patched("bar", UPSTREAM).decode())
        self.assertEqual(widget.read_text(), "Item {}\n")
        self.assertEqual(readme.read_text(), f"Omarchy's bar ({MAC})\nmy notes\n")
        self.assertEqual(sorted(self.state()["edits"]), ["Bar.qml", "README.md", "widgets/Mine.qml"])
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "ok")
        self.assertIn("your edits kept: Bar.qml", d)
        # The next update merges against what OmacVM wrote this time.
        self.shell("bar", MAC)
        self.assertEqual(self.follow(), 0)
        self.assertIn("// mine: stays", self.entry().read_text())

    def test_overlapping_edit_keeps_the_copy_and_says_so(self):
        self.follow(install=True)
        line = self.changed_line(self.patched("bar", MAC), self.patched("bar", UPSTREAM))
        self.edit(self.entry(), line, line.rstrip("\n") + " // mine\n")
        before = self.files(self.copy())
        n = self.restarts
        self.shell("bar", UPSTREAM)
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.files(self.copy()), before, "the copy stays exactly as it was")
        self.assertEqual(self.restarts, n)
        s = self.state()
        self.assertEqual((s["result"], s["files"]), ("conflict", ["Bar.qml"]))
        marked = (self.home / ".local/state/omanotch/copies/bar/conflict/Bar.qml").read_text()
        self.assertIn("<<<<<<< your copy", marked)
        self.assertIn(">>>>>>> Omarchy's new with OmacVM's patch", marked)
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "warn")
        self.assertIn("your edits overlap Omarchy's changes in Bar.qml", d)
        # Not tried again until something changes; the background followed.
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.files(self.copy()), before)
        self.assertFalse(self.m.needs_work())
        # Your copy taking Omarchy's change too: it merges.
        self.entry().write_text(self.entry().read_text().replace(line.rstrip("\n") + " // mine\n", line))
        self.assertTrue(self.m.needs_work())
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.state()["result"], "current")
        self.assertFalse((self.home / ".local/state/omanotch/copies/bar/conflict").exists())

    def test_a_copy_that_does_not_load_goes_back(self):
        self.follow(install=True)
        before = {n: self.files(self.copy(n)) for n in ("bar", "background")}
        self.shell("bar", UPSTREAM)
        self.shell("background", UPSTREAM)
        self.refuse = {"bar": "Bar.qml:120: TypeError: Cannot read property 'x' of undefined"}
        n = self.restarts
        self.assertEqual(self.follow(), 1)
        self.assertEqual(self.restarts, n + 2, "a restart to try, one to go back")
        self.assertEqual(self.files(self.copy("bar")), before["bar"], "every file as it was")
        self.assertNotEqual(self.files(self.copy("background")), before["background"], "the background loaded: it stays")
        self.assertEqual(self.state("bar")["result"], "rolled-back")
        self.assertFalse((self.home / ".local/state/omanotch/copies/bar/pending").exists())
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "warn")
        self.assertIn("did not load", d)
        # Not again for the same update...
        self.refuse = {}
        n = self.restarts
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.restarts, n)
        # ... but for the next one.
        self.shell("bar", UPSTREAM, change=lambda d: (d / "README.md").write_text("next\n"))
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.entry().read_bytes(), self.patched("bar", UPSTREAM))

    def test_a_refresh_cut_short_is_taken_back(self):
        self.follow(install=True)
        before = self.files(self.copy())
        self.shell("bar", UPSTREAM)
        c = self.m.COPIES[0]
        p = self.m.plan(c, False)
        self.m.apply(c, p["ours_raw"], p["result"], p["stock_entry"])   # then the VM went off
        self.assertNotEqual(self.files(self.copy()), before)
        self.assertTrue(self.m.needs_work())
        self.refuse = {"bar": "TypeError"}
        self.assertEqual(self.follow(), 1)
        self.assertEqual(self.files(self.copy()), before)

    def test_a_shell_that_did_not_restart_tries_again_later(self):
        """Locked between the look and the restart: Omarchy refuses the
        restart; the files go back and it is tried again (not a failure)."""
        self.follow(install=True)
        before = self.files(self.copy())
        self.shell("bar", UPSTREAM)
        self.refuse = self.m.LATER
        self.assertEqual(self.follow(), 3)
        self.assertEqual(self.files(self.copy()), before)
        self.assertEqual(self.state()["result"], "current")
        self.assertTrue(self.m.needs_work())
        self.refuse = {}
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.entry().read_bytes(), self.patched("bar", UPSTREAM))

    def test_shell_colors_lines_are_not_your_edits(self):
        self.follow(install=True)
        for p in [self.entry(), self.entry().with_name("Bar.qml.before-notchbar"), self.copy() / "widgets/Indicators.qml"]:
            p.write_text(re.sub(r"(?m)^import QtQuick$", PIN, p.read_text()))
        self.shell("bar", UPSTREAM)
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.state()["edits"], [])
        self.assertEqual(self.entry().read_bytes(), self.patched("bar", UPSTREAM))

    def test_your_manifest_name_stays(self):
        self.follow(install=True)
        m = json.loads((self.copy() / "manifest.json").read_text())
        m["name"] = "Gilles' bar"
        (self.copy() / "manifest.json").write_text(json.dumps(m, indent=4))
        MANIFESTS["bar"]["version"] = "1.1.0"
        try:
            self.shell("bar", UPSTREAM)
        finally:
            MANIFESTS["bar"]["version"] = "1.0.0"
        self.assertEqual(self.follow(), 0)
        m = json.loads((self.copy() / "manifest.json").read_text())
        self.assertEqual((m["name"], m["version"], m["id"]), ("Gilles' bar", "1.1.0", f"{USER}.bar"))

    def test_a_new_patch_keeps_your_edits(self):
        self.follow(install=True)
        mine = self.quiet_line(self.patched("bar", MAC), self.patched("bar", MAC))
        self.edit(self.entry(), mine, mine + "  // mine\n")
        self.newer_patch()
        self.assertEqual(self.follow(), 0)
        text = self.entry().read_text()
        self.assertIn("  // mine\n", text)
        self.assertIn("// newer patch", text)

    # What each older bar patch left out, made from this one (so the inputs
    # follow it): v44 (#849) as this one on Omarchy 4.5, v42 (#765) without
    # step 11 (#760), 3.4.2's v41 without step 10 either.
    STEP_11 = ("    # 11. Omarchy 4.5: the NOTCH bar's workspaces from the copy (#760).\n"
               "    if form45:\n        text = workspaces_45(text)\n",
               '    "  function notchRegistryComponent(name, entry, custom, role, ours, firstParty) {\\n",  # 11. NOTCH\'s workspaces (#760)\n',
               '    "        WidgetPool { id: horizontalPool; notchRole: barWindow.notchRole }\\n",  # 11.\n',
               '    "      return root.notchRegistryComponent(registryName, w[registryName], customType, '
               'pool ? pool.notchRole : \\"\\", root.notchWorkspacesComponent, firstParty)\\n",  # 11.\n',
               '    "skip: root.notchSkipOn, workspaces: root.notchWorkspacesFrom(),\\n",  # 11.\n')
    STEP_10 = ("    if form46:\n        text = peek_46(text)\n    elif form45:\n        text = peek_45(text)\n",
               '    "hovered && root.notchPeeksAt(barWindow, parent, point.position, ",       # 10. the peek where the indicators are\n',
               '    "    onNotchPeekPlaceChanged: if (notchPeekBlock) Qt.callLater(root.notchIndicatorTick)\\n",  # 10.\n')

    def older_patcher(self, real, version):
        cur = int(re.search(r"^VERSION = (\d+)$", real, re.M).group(1))
        old = real.replace("VERSION = %d\n" % cur, "VERSION = %d\n" % version)
        for piece in (self.STEP_11 if version < 43 else ()) + (self.STEP_10 if version < 42 else ()):
            self.assertEqual(old.count(piece), 1, piece)
            old = old.replace(piece, "")
        return old

    def test_a_45_copy_from_an_older_bar_patch_with_your_edit_becomes_the_current_one(self):
        # 3.4.2's patch (v41), #765's (v42), #849's (v44) or 3.7.0's (v45)
        # made a 4.5 VM's copy, which has an edit of the owner's; this patch
        # (v46: full-screen apps in the strip, #890; v45: Omarchy 4.6, #877; v44: a drag from the strip, #849; v43: the NOTCH bar's
        # workspaces from the copy, #760; v42's indicators' peek, #763 #764)
        # merges in, the edit stays, the widget stays patched, and patching
        # again changes nothing.
        real = (self.lib / "bar/apply-patch.py").read_text()
        cur = int(re.search(r"^VERSION = (\d+)$", real, re.M).group(1))
        self.assertEqual(cur, 46)
        for version in (41, 42, 44, 45):
            with self.subTest(version=version):
                (self.lib / "bar/apply-patch.py").write_text(self.older_patcher(real, version))
                self.reset(UP45)
                self.follow(install=True)
                text = self.entry().read_text()
                self.assertIn("// omarchy-notch-bar patch v%d\n" % version, text)
                self.assertEqual("notchRegistryComponent" in text, version >= 43)
                self.assertEqual("root.notchPeeksAt(barWindow" in text, version >= 42)
                mine = self.quiet_line(self.entry().read_bytes(), self.patched("bar", UP45))
                self.edit(self.entry(), mine, mine + "  // mine: stays\n")
                (self.lib / "bar/apply-patch.py").write_text(real)
                n = self.restarts
                self.assertEqual(self.follow(), 0)
                self.assertEqual(self.restarts, n + 1)
                text = self.entry().read_text()
                self.assertEqual(text.replace(mine + "  // mine: stays\n", mine), self.patched("bar", UP45).decode())
                self.assertIn("// omarchy-notch-bar patch v%d\n" % cur, text)
                self.assertEqual(text.count("root.notchPeeksAt(barWindow, parent, point.position, "), 1)
                self.assertEqual(text.count("pool ? pool.notchRole : \"\", root.notchWorkspacesComponent, firstParty)"), 1)
                self.assertIn("notchParkedScreen", (self.copy() / "widgets/Workspaces.qml").read_text())
                self.assertEqual(self.check()["bar copy"][0], "ok")
                self.assertNotIn("NOTCH workspaces", self.check())
                self.assertEqual(self.state()["edits"], ["Bar.qml"])
                # Patching it again: the patcher says so and writes nothing.
                out = subprocess.run([sys.executable, str(self.lib / "bar/apply-patch.py"), str(self.entry())],
                                     capture_output=True, text=True)
                self.assertEqual((out.returncode, out.stdout.strip()), (0, "already patched (v%d)" % cur))
                self.assertEqual(self.entry().read_text(), text)
                n = self.restarts
                self.assertEqual(self.follow(), 0)
                self.assertEqual(self.restarts, n, "nothing changed: no restart")

    def newer_patch(self):
        """OmacVM's patch changes: the bar patcher adds a line."""
        src = (self.lib / "bar/apply-patch.py").read_text()
        src = src.replace('    open(path, "w").write(text)\n    print("patched")',
                          '    text = text.replace(VERSION_LINE, VERSION_LINE + "\\n  // newer patch", 1)\n'
                          '    open(path, "w").write(text)\n    print("patched")')
        self.assertIn("// newer patch", src)
        (self.lib / "bar/apply-patch.py").write_text(src)

    def old_copy(self, which=MAC, version=None):
        """A copy as install.sh made it before 3.1.12: clone, backup, patch in place, no record."""
        self.clone("omarchy.bar")
        shutil.copy(self.entry(), self.entry().with_name("Bar.qml.before-notchbar"))
        text = self.patched("bar", which)
        if version:
            text = re.sub(rb"patch v\d+", b"patch v%d" % version, text, count=1)
        self.entry().write_bytes(text)

    @property
    def backup(self):
        return self.plugins / f".{USER}.bar.before-3.1.13"

    def test_a_copy_from_before_this_as_omacvm_made_it_gets_its_record(self):
        """Nothing to keep: no backup, no file written, no restart, no note."""
        self.old_copy()
        self.clone("omarchy.background")   # its copy as install.sh made it too
        bg = self.entry("background")
        shutil.copy(bg, bg.with_name("Background.qml.before-notchbar"))
        bg.write_bytes(self.patched("background", MAC))
        before, n = self.files(self.copy()), self.restarts
        self.assertEqual(self.follow(install=True), 0)
        self.assertEqual(self.files(self.copy()), before)
        self.assertEqual(self.restarts, n)
        self.assertFalse(self.backup.exists())
        self.assertEqual((self.state()["result"], self.state().get("backup")), ("current", None))
        self.assertEqual(self.check()["bar copy"][0], "ok")
        # From now on Omarchy's updates merge.
        self.shell("bar", UPSTREAM)
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.entry().read_bytes(), self.patched("bar", UPSTREAM))

    def test_a_copy_from_before_this_with_edits_is_kept_aside_and_made_new(self):
        self.old_copy()
        mine = self.quiet_line(self.patched("bar", MAC), self.patched("bar", UPSTREAM))
        self.edit(self.entry(), mine, mine + "  // mine\n")
        (self.copy() / "widgets/Mine.qml").write_text("Item {}\n")
        before = self.files(self.copy())
        self.assertEqual(self.follow(install=True), 0)
        # The whole folder as it was, hidden beside it; the copy is what OmacVM makes.
        self.assertEqual(self.files(self.backup), before)
        self.assertEqual(self.entry().read_bytes(), self.patched("bar", MAC))
        self.assertFalse((self.copy() / "widgets/Mine.qml").exists())
        s = self.state()
        self.assertEqual((s["result"], s["edits"], s["backup"]), ("current", [], str(self.backup)))
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "warn")
        self.assertIn("made new from Omarchy's bar on ", d)
        self.assertIn(f"in ~/.config/omarchy/plugins/.{USER}.bar.before-3.1.13, in case you had changed it", d)
        # Once: the next run (Update VM again) changes nothing, no second backup.
        n, copy_now = self.restarts, self.files(self.copy())
        self.assertEqual(self.follow(install=True), 0)
        self.assertEqual((self.restarts, self.files(self.copy())), (n, copy_now))
        self.assertEqual(sorted(p.name for p in self.plugins.iterdir() if p.name.startswith(".")), [self.backup.name])
        # A later Omarchy update merges, and the note stays while the backup is there.
        self.shell("bar", UPSTREAM)
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.entry().read_bytes(), self.patched("bar", UPSTREAM))
        self.assertEqual(self.check()["bar copy"][0], "warn")
        # Deleted, or two weeks old: no more note.
        shutil.rmtree(self.backup)
        self.assertEqual(self.check()["bar copy"][0], "ok")

    def test_the_note_goes_after_two_weeks(self):
        self.old_copy(version=1)
        self.assertEqual(self.follow(install=True), 0)
        self.assertEqual(self.check()["bar copy"][0], "warn")
        f = self.home / ".local/state/omanotch/copies/bar/state.json"
        s = json.loads(f.read_text())
        s["backup_at"] = "2026-01-01 10:00"
        f.write_text(json.dumps(s))
        self.assertEqual(self.check()["bar copy"][0], "ok")
        self.assertTrue(self.backup.exists(), "the backup itself stays")

    def test_an_older_patch_and_omarchy_are_made_new(self):
        """Made from omarchy-mac's bar with an older patch, Omarchy is upstream's now."""
        self.old_copy(version=1)
        self.shell("bar", UPSTREAM)
        old = self.files(self.copy())
        self.assertEqual(self.follow(install=True), 0)
        self.assertEqual(self.files(self.backup), old)
        self.assertEqual(self.entry().read_bytes(), self.patched("bar", UPSTREAM))
        self.assertEqual(self.entry().with_name("Bar.qml.before-notchbar").read_bytes(),
                         (SHELLS / UPSTREAM / "shell/plugins/bar/Bar.qml").read_bytes())

    def test_a_copy_made_new_that_does_not_load_goes_back(self):
        self.old_copy(version=1)
        before = self.files(self.copy())
        self.refuse = {"bar": "TypeError"}
        self.assertEqual(self.follow(install=True), 1)
        self.assertEqual(self.files(self.copy()), before)
        self.assertFalse(self.backup.exists(), "the copy is that one again: no backup")
        self.assertEqual(self.state()["result"], "rolled-back")

    def test_a_copy_3_1_12_could_not_take_over_is_made_new(self):
        """3.1.12 left such a copy as it was ("unknown"); now it is made new."""
        self.old_copy()
        self.shell("bar", UPSTREAM)
        st = self.home / ".local/state/omanotch/copies/bar"
        st.mkdir(parents=True)
        (st / "state.json").write_text(json.dumps({"result": "unknown", "why": "made from an older Omarchy"}))
        self.assertTrue(self.m.needs_work())
        self.assertEqual(self.follow(), 0)
        self.assertTrue(self.backup.exists())
        self.assertEqual(self.entry().read_bytes(), self.patched("bar", UPSTREAM))
        self.assertEqual(self.state()["result"], "current")

    def test_a_patch_that_does_not_fit_keeps_the_copy(self):
        self.follow(install=True)
        before = self.files(self.copy())
        self.shell("bar", UPSTREAM, change=lambda d: (d / "Bar.qml").write_text(
            (d / "Bar.qml").read_text().replace('  property string home: Quickshell.env("HOME")\n', "")))
        self.assertEqual(self.follow(), 0)
        self.assertEqual(self.files(self.copy()), before)
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "warn")
        self.assertIn("OmacVM's patch does not fit", d)

    # ---- #877: a copy that cannot be used is not left in use ----
    MISFIT = {"bar": "apply-patch: could not find the bar's margins (Omarchy changed it?)",
              "background": "apply-patch: could not find the wallpaper's visible line (Omarchy changed it?)"}

    def misfit_patchers(self):
        """3.6.1's patchers on Omarchy 4.6 (#877): they stop. Returns a
        function that puts the real ones back (an Update VM with a fit)."""
        real = {n: (self.lib / n / "apply-patch.py").read_text() for n in self.MISFIT}
        for n, why in self.MISFIT.items():
            (self.lib / n / "apply-patch.py").write_text(f"import sys\nsys.exit({why!r})\n")
        return lambda: [(self.lib / n / "apply-patch.py").write_text(t) for n, t in real.items()]

    def no_up_to_date(self):
        lines = []
        self.m.print = lambda *a, **k: lines.append(" ".join(map(str, a)))
        self.assertEqual(self.m.main(["--wait"]), 0)
        self.assertFalse(any("up to date" in l for l in lines), lines)
        return lines

    def test_45_copies_on_46_with_a_patch_that_does_not_fit_go_out_of_use(self):
        # The user's report: Omarchy 4.5.0-3 -> 4.6.0-1 with 3.6.1's patches.
        self.reset(UP45)
        self.follow(install=True)
        written = {n: self.files(self.copy(n)) for n in ("bar", "background")}
        fits = self.misfit_patchers()
        self.shell("bar", UP46)
        self.shell("background", UP46)
        n = self.restarts
        self.assertEqual(self.follow(), 0)
        for name in ("bar", "background"):
            self.assertEqual(self.files(self.copy(name)), written[name], "the copy itself stays as it is")
            self.assertEqual(self.state(name)["result"], "misfit")
            self.assertTrue(self.state(name)["inactive"])
            st, d = self.check()[f"{name} copy"]
            self.assertEqual(st, "warn")
            self.assertIn(f"not in use, Omarchy's own {name} instead", d)
            self.assertIn(self.MISFIT[name].split(": ", 1)[1], d)
        self.assertEqual(self.in_use, {"bar": "omarchy.bar", "background": "omarchy.background"})
        self.assertEqual(self.restarts, n + 1, "one restart: Omarchy's own bar draws from a fresh shell")
        self.assertIn(["hyprctl", "layers", "-j"], self.ran, "and it is looked for")
        self.assertEqual([t for t, _ in self.notes], ["Omanotch: Omarchy's own bar for now",
                                                      "Omanotch: Omarchy's own background for now"])
        # Never "up to date", and nothing again for the same Omarchy.
        self.assertFalse(self.m.needs_work())
        self.assertIn("bar copy: not updated (misfit)", "\n".join(self.no_up_to_date()))
        self.in_use, n = {}, self.restarts
        self.assertEqual(self.follow(), 0)
        self.assertEqual((self.in_use, self.restarts, len(self.notes)), ({}, n, 2))
        # An Update VM brings a patch that fits: the copies come back by themselves.
        fits()
        self.assertTrue(self.m.needs_work())
        self.assertEqual(self.follow(), 0)
        for name in ("bar", "background"):
            self.assertEqual(self.entry(name).read_bytes(), self.patched(name, UP46))
            self.assertEqual(self.state(name)["result"], "current")
            self.assertNotIn("inactive", self.state(name))
            self.assertEqual(self.check()[f"{name} copy"][0], "ok")
        self.assertEqual(self.in_use, {"bar": f"{USER}.bar", "background": f"{USER}.background"})
        self.assertEqual(self.must_answer[-1], {"bar", "background"}, "the bar copy back must answer")
        self.assertNotIn("ScreenMoveRemap", self.entry().read_text())

    def test_a_copy_361_left_in_use_goes_out_of_use(self):
        # 3.6.1 recorded the misfit but left the copy in use: the next look does it.
        self.reset(UP45)
        self.follow(install=True)
        self.misfit_patchers()
        self.shell("bar", UP46)
        self.shell("background", UP46)
        self.follow()
        for name in ("bar", "background"):
            s = self.state(name)
            del s["inactive"]
            (self.home / ".local/state/omanotch/copies" / name / "state.json").write_text(json.dumps(s))
        self.in_use = {}
        self.assertTrue(self.m.needs_work())
        self.follow()
        self.assertEqual(self.in_use, {"bar": "omarchy.bar", "background": "omarchy.background"})

    def test_a_copy_back_that_does_not_load_goes_out_again(self):
        self.reset(UP45)
        self.follow(install=True)
        fits = self.misfit_patchers()
        self.shell("bar", UP46)
        self.shell("background", UP46)
        self.follow()
        fits()
        self.refuse = {"bar": "Bar.qml[12:3]: TypeError: x"}
        self.assertEqual(self.follow(), 1)
        self.assertEqual(self.in_use["bar"], "omarchy.bar", "the copy that did not fit is back, out of use")
        self.assertEqual(self.in_use["background"], f"{USER}.background")
        self.assertTrue(self.state("bar")["inactive"])

    def test_omarchys_own_bar_not_showing_is_said(self):
        self.reset(UP45)
        self.follow(install=True)
        self.misfit_patchers()
        self.shell("bar", UP46)
        self.shell("background", UP46)
        lines = []
        self.m.print = lambda *a, **k: lines.append(" ".join(map(str, a)))
        self.stock_bar = False
        self.follow()
        self.assertIn("bar copy: Omarchy's own bar does not show yet (see omacvm check)", lines)

    def test_no_switch_command_leaves_the_copy_in_use_and_says_so(self):
        # omarchy-mac without omarchy-plugin-enable or omarchy-bar-use.
        self.m.which = lambda name: None
        self.shell("bar", MAC, change=lambda d: (d / "Bar.qml").write_text(
            (d / "Bar.qml").read_text().replace('  property string home: Quickshell.env("HOME")\n', "")))
        self.follow(install=False)
        self.assertEqual(self.in_use, {})
        self.assertNotIn("inactive", self.state("bar") if (self.home / ".local/state/omanotch/copies/bar/state.json").exists() else {})

    def test_the_stopgap_is_replaced(self):
        # The user's stopgap on 4.6 with 3.6.1: 4.5's ScreenMoveRemap.qml in
        # both copies, two bindings out of Bar.qml, a Bar.qml.bak.*. The next
        # Update VM makes clean 4.6 copies; the folders before stay beside them.
        self.reset(UP45)
        self.follow(install=True)
        fits = self.misfit_patchers()
        self.shell("bar", UP46)
        self.shell("background", UP46)
        self.follow()
        remap = "import QtQuick\nItem { property bool remapping: false }\n"
        for name in ("bar", "background"):
            (self.copy(name) / "ScreenMoveRemap.qml").write_text(remap)
        bar = self.entry().read_text()
        (self.copy() / "Bar.qml.bak.1765100000").write_text(bar)
        for line in ("    api.centerSectionRevealHeld = Qt.binding(function() { return root.centerSectionRevealHeld })\n",
                     "    api._centerHoverRevealSuppressed = Qt.binding(function() { return root.centerHoverRevealSuppressed })\n"):
            self.assertEqual(bar.count(line), 1, line)
            bar = bar.replace(line, "")
        self.entry().write_text(bar)
        fits()
        self.assertEqual(self.follow(), 0)
        for name in ("bar", "background"):
            files = self.files(self.copy(name))
            self.assertNotIn("ScreenMoveRemap.qml", files)
            self.assertFalse([f for f in files if ".bak" in f])
            self.assertEqual(self.entry(name).read_bytes(), self.patched(name, UP46))
            self.assertEqual(self.check()[f"{name} copy"][0], "warn", "made new: says where the copy before is")
            kept = pathlib.Path(self.state(name)["backup"])
            self.assertTrue(kept.name.startswith(f".{USER}.{name}."), kept)
            self.assertTrue((kept / "ScreenMoveRemap.qml").exists())
        self.assertTrue((pathlib.Path(self.state("bar")["backup"]) / "Bar.qml.bak.1765100000").exists())
        self.assertEqual(self.in_use, {"bar": f"{USER}.bar", "background": f"{USER}.background"})

    # ---- #877: before a copy is used, it names only what the shell has ----
    def test_a_patch_whose_result_names_a_gone_ui_type_does_not_fit(self):
        self.reset(UP46)
        real = (self.lib / "background/apply-patch.py").read_text()
        (self.lib / "background/apply-patch.py").write_text(real.replace(
            '    open(path, "w").write(text)\n',
            '    text = text.replace("  Variants {\\n", "  ScreenMoveRemap { }\\n  Variants {\\n", 1)\n'
            '    open(path, "w").write(text)\n'))
        self.follow(install=True)
        s = self.state("background")
        self.assertEqual(s["result"], "misfit")
        self.assertTrue(s["why"].endswith("names what this Omarchy lacks: ScreenMoveRemap"), s["why"])
        self.assertEqual(self.in_use.get("background"), "omarchy.background")
        self.assertEqual(self.state("bar")["result"], "current")

    def test_a_shell_update_outside_the_plugins_is_checked(self):
        # Omarchy's bar plugin unchanged, but its Ui and bar API are 4.6's:
        # the 4.5 copy cannot load, and its patch on 4.5's bar names the same.
        self.reset(UP45)
        self.follow(install=True)
        self.assertFalse(self.m.needs_work())
        for f in ("qmldir", "PluginBarApi.qml"):
            shutil.copy(SHELLS / UP46 / "shell/Ui" / f, self.omarchy / "shell/Ui" / f)
        self.assertTrue(self.m.needs_work())
        self.follow()
        self.assertEqual(self.state("bar")["result"], "misfit")
        for gone in ("ScreenMoveRemap", "PluginBarApi.centerSectionRevealHeld", "PluginBarApi._setCenterHoverRevealSuppressed"):
            self.assertIn(gone, self.state("bar")["why"])
        self.assertEqual(self.in_use, {"bar": "omarchy.bar", "background": "omarchy.background"})

    def test_unloadable_on_omarchys_own_files(self):
        def stock(which, name):
            entry = "Bar.qml" if name == "bar" else "Background.qml"
            return {entry: (SHELLS / which / "shell/plugins" / name / entry).read_bytes()}
        self.shell("bar", UP46)
        self.assertEqual(self.m.unloadable(stock(UP46, "bar")), [])
        self.assertEqual(self.m.unloadable({"Bar.qml": self.patched("bar", UP46)}), [])
        self.assertEqual(self.m.unloadable(stock(UP45, "background")),
                         ["Background.qml: ScreenMoveRemap (no such Ui type in this Omarchy)"])
        # The copy's own file of that name, or an inline component, is its own.
        own = dict(stock(UP45, "background"), **{"ScreenMoveRemap.qml": b"import QtQuick\nItem {}\n"})
        self.assertEqual(self.m.unloadable(own), [])
        self.assertEqual([g.split(": ", 1)[1] for g in self.m.unloadable(stock(UP45, "bar"))], [
            "ScreenMoveRemap (no such Ui type in this Omarchy)",
            "PluginBarApi._centerHoverRevealSuppressed (not in this Omarchy's bar API)",
            "PluginBarApi._setCenterHoverRevealSuppressed (not in this Omarchy's bar API)",
            "PluginBarApi.centerSectionRevealHeld (not in this Omarchy's bar API)"])
        self.shell("bar", UP45)
        self.assertEqual(self.m.unloadable(stock(UP45, "bar")), [])
        self.assertEqual([g.split(": ", 1)[1] for g in self.m.unloadable(stock(UP46, "bar"))], [
            "EdgeMist (no such Ui type in this Omarchy)",
            "PluginBarApi.barHidden (not in this Omarchy's bar API)",
            "PluginBarApi.sessionLocked (not in this Omarchy's bar API)"])
        # omarchy-mac: no Ui list or bar API to check against.
        self.shell("bar", MAC)
        self.assertEqual(self.m.unloadable(stock(UP45, "bar")), [])

    def test_locked_session_waits(self):
        self.follow(install=True)
        self.shell("bar", UPSTREAM)
        self.locked = True
        before = self.files(self.copy())
        self.assertEqual(self.follow(), 3)
        self.assertEqual(self.files(self.copy()), before)
        self.assertTrue(self.m.needs_work())
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "ok")
        self.assertIn("follows when the session is unlocked", d)

    def busy_shell(self, looks):
        """The real lock rule, the shell running but not answering for LOOKS
        pings, then open; a clock that moves only with time.sleep. -> pings"""
        pings, clock = [], [0.0]
        stand_in = self.m.run

        def run(cmd, timeout=30, errors=False):
            if cmd == ["omarchy-shell", "shell", "ping"]:
                pings.append(clock[0])
                return (1 if len(pings) <= looks else 0), ""
            if cmd[:1] == ["pgrep"]:
                return 0, "4242"
            if cmd == ["omarchy-shell", "lock", "status"]:
                return 0, status(False)
            return stand_in(cmd, timeout, errors)
        self.m.run = run
        self.m.session_locked = self.real_session_locked
        for name, fake in (("monotonic", lambda: clock[0]), ("sleep", lambda s: clock.__setitem__(0, clock[0] + s))):
            patcher = mock.patch.object(self.m.time, name, side_effect=fake)
            patcher.start()
            self.addCleanup(patcher.stop)
        return pings

    def test_install_waits_for_a_shell_that_does_not_answer_yet(self):
        # Omanotch's install right after a shell restart: a first install
        # without the bar copy stops (install.sh), so it waits up to 20 s.
        pings = self.busy_shell(3)
        self.assertEqual(self.follow(install=True), 0)
        self.assertTrue(self.entry().is_file())
        self.assertTrue(self.entry("background").is_file())
        self.assertEqual(len(pings), 4)

    def test_a_shell_that_never_answers_counts_as_locked(self):
        pings = self.busy_shell(10 ** 6)
        self.assertEqual(self.follow(install=True), 3)
        self.assertFalse(self.copy().exists())
        self.assertTrue(20 <= pings[-1] < 22, pings[-1])
        self.assertEqual(self.follow(), 3)       # the service: no wait (it waits for a quiet moment itself)
        self.assertTrue(20 <= pings[-1] < 22, pings[-1])

    def test_a_removed_copy(self):
        self.follow(install=True)
        shutil.rmtree(self.copy())
        self.assertEqual(self.follow(), 0)
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "warn")
        self.assertIn("is gone", d)
        self.assertEqual(self.follow(install=True), 0)
        self.assertEqual(self.check()["bar copy"][0], "ok")


    def test_a_clone_that_fails_says_why(self):
        """#829's report: "made no copy ()": omarchy-plugin-clone's reason is on stderr."""
        self.clone_fails = "omarchy-plugin-clone: cloned plugin 'u.bar' was not discovered"
        self.follow(install=True)
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "warn")
        self.assertIn("made no copy (omarchy-plugin-clone: cloned plugin 'u.bar' was not discovered)", d)
        self.clone_fails = ""
        self.assertEqual(self.follow(install=True), 0)
        self.assertEqual(self.check()["bar copy"][0], "ok")

    def test_a_folder_without_bar_qml_is_not_the_copy_back(self):
        """The copy's folder is there, its Bar.qml is not, and the clone fails: the check says why."""
        self.follow(install=True)
        self.entry().unlink()
        self.clone_fails = "omarchy-plugin-clone: cannot write to the plugins folder"
        self.follow(install=True)
        st, d = self.check()["bar copy"]
        self.assertEqual(st, "warn")
        self.assertIn("made no copy (omarchy-plugin-clone: cannot write to the plugins folder)", d)

    def test_what_counts_as_not_loading(self):
        """The shell's log as Quickshell writes it: errors naming the copy
        count, binding loops (Omarchy's own bar has them) and other files do not."""
        where = f"/plugins/{USER}.bar/"
        log = "\n".join([
            "2026-10-13 13:59:27.799  WARN scene: QML Bar at file:///home/x/.config/omarchy/plugins/tester.bar/Bar.qml[12:1]: Binding loop detected for property \"displayCutouts\":",
            "file:///home/x/.config/omarchy/plugins/tester.bar/Bar.qml:774:3",
            "2026-10-13 13:59:27.826  WARN scene: file:///usr/share/omarchy/shell/plugins/bar/indicators/Dictation.qml[-1:-1]: No such file or directory",
            "2026-10-13 13:59:28.001  WARN scene: QML Item: Cannot read property 'x' of undefined",
            "file:///home/x/.config/omarchy/plugins/tester.bar/Bar.qml:401: TypeError",
            "2026-10-13 13:59:28.100  INFO quickshell: Configuration Loaded",
        ])
        bad = [e for e in self.m.log_entries(log) if where in e and self.m.ERROR.search(e) and "Binding loop" not in e]
        self.assertEqual(len(bad), 1)
        self.assertIn("Cannot read property", bad[0])
        # The bar's own warning when the copy's workspaces widget is gone or
        # does not load (#760) is no failure to load, also with the copy's
        # path in front: else a widget the owner deleted would roll back every
        # later patch.
        src = (GUEST / "bar/apply-patch.py").read_text()
        m = re.search(r'console\.warn\("(omanotch: NOTCH workspaces: [^"]*\()" \+ \(gone \? "(\w+)" : "(\w+)"\) \+ "(\))"\)', src)
        self.assertIsNotNone(m)
        for word in (m.group(2), m.group(3)):
            line = m.group(1).replace("\\'", "'") + word + m.group(4)
            self.assertNotIn("/", line)
            for entry in (f"2026-11-09 18:00:00.000  WARN qml: {line}",
                          f"2026-11-09 18:00:00.000  WARN scene: file:///home/x/.config/omarchy/plugins/tester.bar/Bar.qml:1012: {line}"):
                self.assertFalse(self.m.ERROR.search(entry), entry)

    def test_notch_workspaces_warns_when_the_copys_widget_is_not_patched(self):
        # Omarchy 4.5 (#760): the strip's workspaces are the bar copy's own
        # widget with the patch; gone or unpatched, check says so and how.
        self.reset(UP45)
        self.follow(install=True)
        self.assertNotIn("NOTCH workspaces", self.check())
        ws = self.copy() / "widgets/Workspaces.qml"
        stock = (SHELLS / UP45 / "shell/plugins/bar/widgets/Workspaces.qml").read_bytes()
        ws.write_bytes(stock)
        st, d = self.check()["NOTCH workspaces"]
        self.assertEqual(st, "warn")
        self.assertIn("widgets/Workspaces.qml has no Omanotch patch", d)
        # $USER as typed, not the login: no user name in a report (#760).
        self.assertIn("Delete ~/.config/omarchy/plugins/$USER.bar, then repair Omanotch", d)
        self.assertNotIn(USER, d)
        ws.unlink()
        st, d = self.check()["NOTCH workspaces"]
        self.assertEqual(st, "warn")
        self.assertIn("widgets/Workspaces.qml is gone", d)
        # Omarchy changed its widget so the patch does not fit: re-cloning
        # would not help, so the line says that instead.
        changed = stock.replace(b"return screen ? Hyprland.monitorFor(screen) : Hyprland.focusedMonitor",
                                b"return Hyprland.focusedMonitor")
        self.assertNotEqual(changed, stock)
        (self.omarchy / "shell/plugins/bar/widgets/Workspaces.qml").write_bytes(changed)
        st, d = self.check()["NOTCH workspaces"]
        self.assertEqual(st, "warn")
        self.assertIn("Omarchy changed its workspaces widget", d)
        # No copy: no line (the copy's own line says it is gone).
        shutil.rmtree(self.copy())
        self.assertNotIn("NOTCH workspaces", self.check())

    def test_notch_workspaces_no_line_before_45(self):
        # Omarchy 4.0 (omarchy-mac) and upstream's October bar have no such
        # widget: OmacVM's own omacvm.workspaces covers NOTCH there.
        for which in (MAC, UPSTREAM):
            with self.subTest(which):
                self.reset(which)
                self.follow(install=True)
                self.assertNotIn("NOTCH workspaces", self.check())
                # Not even with a widget of that name in the copy.
                ws = self.copy() / "widgets/Workspaces.qml"
                ws.parent.mkdir(exist_ok=True)
                ws.write_text("Item {}\n")
                self.assertNotIn("NOTCH workspaces", self.check())


# Omarchy's `omarchy-shell lock status` as omarchy-mac's shell answers it.
def status(locked, requested=False, sessionLocked=False, secure=False):
    return json.dumps({"locked": locked, "requested": requested, "pending": False, "sessionLocked": sessionLocked,
                       "secure": secure, "realScreens": 1, "passwordPam": True, "fingerprint": False,
                       "authenticating": False, "lastEvent": "unlocked", "lastEventAt": ""}, separators=(",", ":"))


WARN = ('\x1b[33m  WARN\x1b[0m: Detected locale "C" with character encoding "ANSI_X3.4-1968", which is not UTF-8.\n'
        'Qt depends on a UTF-8 locale, and has switched to "C.UTF-8" instead.')


class Locked(unittest.TestCase):
    """session_locked() against the shell's answers (Quickshell 0.3.2's
    isLocked stays true after the first unlock: omarchy-mac#738)."""

    def setUp(self):
        spec = importlib.util.spec_from_file_location("copies_lock", GUEST / "copies.py")
        self.m = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.m)
        self.answers = {}
        self.m.run = lambda cmd, timeout=30: self.answers.get(tuple(cmd[1:]), (1, ""))

    def locked(self, status_answer, is_locked):
        self.answers = {("shell", "ping"): (0, ""), ("lock", "status"): status_answer,
                        ("lock", "isLocked"): (0, is_locked)}
        return self.m.session_locked()

    def test_unlocked_after_an_unlock(self):
        self.assertFalse(self.locked((0, status(True)), "true"))

    def test_lock_screen_up_or_coming(self):
        self.assertTrue(self.locked((0, status(True, requested=True)), "true"))
        self.assertTrue(self.locked((0, status(True, sessionLocked=True)), "true"))
        self.assertTrue(self.locked((0, status(True, requested=True, sessionLocked=True, secure=True)), "true"))
        self.assertTrue(self.locked((0, status(True, secure=True)), "true"))

    def test_never_locked(self):
        self.assertFalse(self.locked((0, status(False)), "false"))

    def test_locale_warning_first(self):
        self.assertFalse(self.locked((0, WARN + "\n" + status(True)), WARN + "\ntrue"))
        self.assertTrue(self.locked((0, WARN + "\n" + status(True, requested=True)), WARN + "\ntrue"))

    def test_without_the_status_call(self):
        self.assertTrue(self.locked((1, ""), "true"))
        self.assertTrue(self.locked((1, ""), WARN + "\ntrue"))
        self.assertFalse(self.locked((1, ""), "false"))
        self.assertFalse(self.locked((0, "Function not found."), "false"))

    def test_no_shell(self):
        self.answers = {}
        self.assertFalse(self.m.session_locked())

    def test_shell_running_not_answering(self):
        # Starting or reloading: a write now could reload its lock screen
        # without the password field (as OmacVM's guest/session-lock.sh).
        self.answers = {("-u", str(os.getuid()), "-x", "quickshell"): (0, "4242")}
        self.assertTrue(self.m.session_locked())


class Waiting(unittest.TestCase):
    """The service (--wait) waits for a quiet moment without its lock file
    held: Omanotch's install (copies.py --install, from Update VM) would wait
    for it, up to 12 hours."""

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.env = dict(os.environ)
        os.environ.update(HOME=str(self.tmp), XDG_STATE_HOME=str(self.tmp / "state"),
                          XDG_RUNTIME_DIR=str(self.tmp / "run"), OMARCHY_PATH=str(self.tmp / "omarchy"))
        spec = importlib.util.spec_from_file_location("copies_wait", GUEST / "copies.py")
        self.m = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.m)
        self.m.print = lambda *a, **k: None

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.env)
        shutil.rmtree(self.tmp)

    def free(self):
        """Another copies.py (Omanotch's install) can take the lock now."""
        import fcntl
        with open(os.path.join(self.m.STATE, ".lock"), "w") as f:
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except OSError:
                return False

    def test_wait_does_not_hold_the_lock(self):
        seen, follows = [], []
        self.m.needs_work = lambda: True
        self.m.wait_quiet = lambda limit=0: seen.append(self.free()) or True
        self.m.follow = lambda install=False: follows.append(self.free()) or 0
        self.assertEqual(self.m.main(["--wait"]), 0)
        self.assertEqual(seen, [True])
        self.assertEqual(follows, [False])   # following holds it

    def test_install_holds_the_lock(self):
        held = []
        self.m.follow = lambda install=False: held.append((install, self.free())) or 0
        self.assertEqual(self.m.main(["--install"]), 0)
        self.assertEqual(held, [(True, False)])


class RestartLogs(unittest.TestCase):
    """restart_and_check() reads what the shell it started logged, whatever
    other Quickshell the restart starts beside it."""

    ERROR = (f"2026-12-31 12:00:00.000  WARN qml: service plugin load failed for {USER}.background: "
             f"qs:///home/x/.config/omarchy/plugins/{USER}.background/Background.qml:683:9: "
             "Cannot assign to non-existent property \"retainWhileLoading\"\n")
    LOADED = "2026-12-31 12:00:00.000  INFO: Configuration Loaded\n"
    COVER = "2026-12-31 12:00:01.000  INFO: Launching config: \"/usr/share/omarchy/shell/restart-cover.qml\"\n"

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        spec = importlib.util.spec_from_file_location("copies_logs", GUEST / "copies.py")
        self.m = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.m)
        self.m.RUNTIME = str(self.tmp)
        self.m.QML_CACHE = str(self.tmp / "qmlcache")
        self.m.time = mock.Mock(time=lambda: 0)
        self.m.run = self.run_command
        self.background = next(c for c in self.m.COPIES if c.name == "background")
        self.background.dir = f"/home/x/.config/omarchy/plugins/{USER}.background"
        self.starts = []   # the logs of the next restart, the newest last
        self.log("before", self.ERROR, 1)

    def log(self, instance, text, mtime):
        p = self.tmp / "quickshell/by-id" / instance / "log.log"
        p.parent.mkdir(parents=True)
        p.write_text(text)
        os.utime(p, (mtime, mtime))

    def run_command(self, cmd, timeout=30, errors=False):
        if cmd == ["omarchy-restart-shell"]:
            for i, (instance, text) in enumerate(self.starts):
                self.log(instance, text, 10 + i)
        return 0, ""

    def bad(self):
        return self.m.restart_and_check([self.background])

    def test_the_restart_covers_log_is_the_newest(self):
        self.starts = [("shell", self.ERROR), ("cover", self.COVER)]
        self.assertEqual(self.bad(), {"background": 'Background.qml:683:9: Cannot assign to non-existent property'
                                                    ' "retainWhileLoading"'})

    def test_a_copy_that_loads(self):
        self.starts = [("shell", self.LOADED), ("cover", self.COVER)]
        self.assertEqual(self.bad(), {})

    def test_no_new_log_is_no_restart(self):
        self.assertEqual(self.bad(), self.m.LATER)


if __name__ == "__main__":
    unittest.main(verbosity=1)
