#!/usr/bin/env python3
"""Omanotch's copies of Omarchy's bar and background follow Omarchy's updates.

usage: copies.py [--install]   follow Omarchy now (install.sh; --install also
                               makes a copy that is missing)
       copies.py --wait        the same once pacman, `omarchy update` and the
                               lock screen are done (omanotch-copies.service,
                               started at login and by OmacVM's pacman hook)
       copies.py --check       one line per copy for omacvm check:
                               status<TAB>name<TAB>detail (status ok or warn)
       copies.py --in-use NAME exit 1 when Omarchy's own plugin is in the
                               copy's place (it did not fit, #877)

Omanotch runs Omarchy's bar and background as copies in
~/.config/omarchy/plugins ($USER.bar, $USER.background: Omarchy's own way to
change a built-in plugin, `omarchy plugin clone`), with its patch in Bar.qml
and Background.qml. Omarchy updates its own plugins the git way
(omarchy-plugin-update): fast-forward only, your changes stay when they do not
touch what comes in, the update is refused with a message when they do, and
it is rolled back when the plugin fails validation. The copies follow the same
rules:

  * Omarchy's plugin changed (an update), or OmacVM's patch did: the copy
    becomes Omarchy's plugin with the patch again (what OmacVM would make
    now), merged three ways with the copy as it is against what OmacVM wrote
    the last time (kept in ~/.local/state/omanotch/copies/NAME/written). Your
    own edits stay when they merge cleanly (git merge-file).
  * They overlap Omarchy's changes, or the patch does not fit Omarchy's new
    file: the copy stays as it is, and omacvm check and the control centre say
    so (the overlapping files, both sides marked, in .../copies/NAME/conflict).
    Tried again when Omarchy, the patch or the copy changes.
  * A copy without a record (made before OmacVM kept one, 3.1.11 and older)
    becomes what OmacVM makes now, once, and that is its record from then on.
    If it differs from that (your edits, an older Omarchy or patch), the whole
    folder is kept first beside it, hidden from Omarchy
    (~/.config/omarchy/plugins/.$USER.bar.before-3.1.13), and omacvm check
    says where for two weeks or until it is deleted.
  * After a change the shell restarts and must load the copies without errors
    (and the bar answer on its notchbar IPC target); otherwise every changed
    file goes back as it was and the shell restarts again.
  * A copy must name only what the installed shell has: the Ui types it uses
    and the PluginBarApi members it sets (#877: Omarchy 4.6 dropped
    ScreenMoveRemap and three of the bar API's members, and a 4.5 copy drew
    no bar at all). A copy that names something gone is made new from
    Omarchy's plugin (the folder before it kept beside it, hidden), and a
    patch whose result would name something gone does not fit.
  * A copy that stays as it is because the patch does not fit, or that could
    not load on this Omarchy, is not left in use: Omarchy's own plugin takes
    its place (shell.json), the shell restarts, and a notification says so.
    The copy comes back by itself once a patch fits again (Update VM).

Lines that shell-colors.py (#376) changes in the copies and in Omarchy's own
files (a marked import) are OmacVM's, not yours: compared without them.
"""
import datetime
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.realpath(__file__))
HOME = os.path.expanduser("~")
USER = os.environ.get("USER") or os.path.basename(HOME)
PLUGINS = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config"), "omarchy/plugins")
STATE = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local/state"), "omanotch/copies")
RUNTIME = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
SHELL_COLORS = "/usr/local/lib/omacvm/shell-colors.py"
QML_CACHE = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.join(HOME, ".cache"), "quickshell/qmlcache")
PACMAN_LOCK = "/var/lib/pacman/db.lck"
BACKUP = ".before-notchbar"
which = shutil.which   # tests replace it


def omarchy_path():
    return os.environ.get("OMARCHY_PATH") or "/usr/share/omarchy"

# shell-colors.py's marked import (OmacVM's, #376): back to the plain import.
PINNED = re.compile(r"^import QtQuick \d+\.\d+ // omacvm #376: QtQuick's own Color \(Qt 6\.12\) would hide Omarchy's[ \t]*$", re.M)


class Copy:
    def __init__(self, name, source, entry, patcher, title, ipc, extras=()):
        self.name, self.source, self.entry, self.title, self.ipc = name, source, entry, title, ipc
        self.patcher = os.path.join(HERE, patcher)
        # Other files of the plugin with a patch of their own: [(file, patcher)].
        # A patcher that has nothing to do leaves its file as Omarchy has it.
        self.extras = [(rel, os.path.join(HERE, p)) for rel, p in extras]
        self.dir = os.path.join(PLUGINS, f"{USER}.{name}")
        self.state = os.path.join(STATE, name)

    def patch_sum(self):
        """What the copy's patch is: the patcher's sum, with its extras' too."""
        if not self.extras:
            return file_sum(self.patcher)
        h = hashlib.sha256(file_sum(self.patcher).encode())
        for rel, p in self.extras:
            h.update(b"\0" + rel.encode() + b"\0" + file_sum(p).encode())
        return h.hexdigest()[:16]

    def state_file(self, *parts):
        return os.path.join(self.state, *parts)


COPIES = [
    # Omarchy 4.5's workspaces widget: the bar's NOTCH surface loads this one
    # instead of the registry's (bar patch step 11, #760), so the strip shows
    # the workspaces of the display it stands in for.
    Copy("bar", "omarchy.bar", "Bar.qml", "bar/apply-patch.py", "bar copy", ipc=True,
         extras=[("widgets/Workspaces.qml", "bar/workspaces-patch.py")]),
    Copy("background", "omarchy.background", "Background.qml", "background/apply-patch.py", "background copy", ipc=False),
]


class Stop(Exception):
    """The copy stays as it is: result (state.json), why, the files, and the
    sums it was tried with (tried again only when one of them changes)."""
    def __init__(self, result, why, files=(), tried=None):
        super().__init__(why)
        self.result, self.why, self.files, self.tried = result, why, list(files), tried


# ---- trees: relative path -> bytes ----

def normalize(rel, data):
    if data is not None and rel.endswith((".qml", BACKUP)):
        try:
            return PINNED.sub("import QtQuick", data.decode("utf-8")).encode("utf-8")
        except UnicodeDecodeError:
            return data
    return data


def read_tree(top):
    """Every file under top (links followed, as omarchy plugin clone copies
    them), normalized. Hidden files and folders and Omanotch's unpatched
    backups are not part of a plugin's files."""
    tree = {}
    for root, dirs, names in os.walk(top, followlinks=True):
        dirs[:] = sorted(d for d in dirs if not d.startswith("."))
        for n in sorted(names):
            if n.startswith(".") or n.endswith((BACKUP, ".omacvm-tmp")):
                continue
            p = os.path.join(root, n)
            try:
                with open(p, "rb") as f:
                    data = f.read()
            except OSError:
                continue
            rel = os.path.relpath(p, top)
            tree[rel] = normalize(rel, data)
    return tree


def tree_sum(tree):
    h = hashlib.sha256()
    for rel in sorted(tree):
        h.update(rel.encode() + b"\0" + hashlib.sha256(tree[rel]).digest())
    return h.hexdigest()[:16]


def file_sum(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()[:16]


def write_file(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".omacvm-tmp"
    with open(tmp, "wb") as f:
        f.write(data)
    if os.path.exists(path):
        shutil.copymode(path, tmp)
    os.replace(tmp, path)


def write_tree(top, tree):
    if os.path.isdir(top):
        shutil.rmtree(top)
    for rel, data in tree.items():
        write_file(os.path.join(top, rel), data)


# ---- what OmacVM makes from Omarchy's plugin ----

def stock_dir(source):
    """Omarchy's own plugin folder (the one omarchy plugin clone copies)."""
    base = os.path.join(omarchy_path(), "shell/plugins")
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return None
    for n in names:
        try:
            with open(os.path.join(base, n, "manifest.json")) as f:
                if json.load(f).get("id") == source:
                    return os.path.join(base, n)
        except (OSError, ValueError, AttributeError):
            continue
    return None


def clone_manifest(data, source, new_id):
    """manifest.json as omarchy-plugin-clone writes it for the copy."""
    m = json.loads(data)
    name = "My " + str(m.get("name") or m.get("id") or source)
    m["id"], m["name"] = new_id, name
    if isinstance(m.get("barWidget"), dict):
        m["barWidget"]["displayName"] = name
    om = m.get("omarchy") if isinstance(m.get("omarchy"), dict) else {}
    om["clonedFrom"] = source
    om.pop("clonePaths", None)
    m["omarchy"] = om
    return m


def dump(obj):
    return (json.dumps(obj, indent=2, ensure_ascii=False) + "\n").encode("utf-8")


def patch_text(c, data, rel=None, patcher=None):
    """A file with OmacVM's patch (the patcher on a scratch copy): the entry
    file, or one of the copy's extras (rel, patcher)."""
    rel, patcher = rel or c.entry, patcher or c.patcher
    with tempfile.TemporaryDirectory() as d:
        p = os.path.join(d, os.path.basename(rel))
        with open(p, "wb") as f:
            f.write(data)
        r = subprocess.run([sys.executable, patcher, p], capture_output=True, text=True)
        if r.returncode != 0:
            last = (r.stderr.strip().splitlines() or ["the patch stopped"])[0]
            raise Stop("misfit", f"OmacVM's patch does not fit Omarchy's {rel} ({last})")
        with open(p, "rb") as f:
            return f.read()


def expected(c, stock):
    """The copy OmacVM makes from Omarchy's plugin (stock: its tree)."""
    if c.entry not in stock or "manifest.json" not in stock:
        raise Stop("misfit", f"Omarchy's {c.source} has no {c.entry} or manifest.json")
    tree = dict(stock)
    tree["manifest.json"] = dump(clone_manifest(stock["manifest.json"], c.source, f"{USER}.{c.name}"))
    tree[c.entry] = patch_text(c, stock[c.entry])
    for rel, patcher in c.extras:
        if rel in stock:
            tree[rel] = patch_text(c, stock[rel], rel, patcher)
    return tree


# ---- what the installed shell has (#877) ----

# Omarchy's Ui types up to now (4.5.0 and 4.6.0's shell/Ui/qmldir): a copy
# that uses one the installed shell no longer has does not load ("X is not a
# type"). The shell a copy was last made on adds its own (state "ui").
KNOWN_UI = frozenset("""
BackgroundMedia BarIconButton BarIconContent BarIndicator BarWidget BorderOverlay BorderSurface Button
ButtonGroup ConfirmDialog CursorSurface Dropdown EdgeMist FilterInput HeroButton IconContentBounds
KeyboardPanel MultiSelect NumberField OpticalGlyph OverlayWindow Panel PanelActionButton PanelController
PanelHero PanelKeyCatcher PanelSectionHeader PanelSeparator PanelSlider PanelToolTip PluginBarApi
PointerMoveGate PopupCard PopupMenuRow ScreenMoveRemap SearchableDropdown SizedImage SpeedTestOverlay
TextField Toggle ToggleSwitch WheelScroll WidgetButton
""".split())
UI_IMPORT = re.compile(r'^\s*import\s+(?:qs\.Ui|"[./]*Ui/?")\s*(?:as\s+\w+)?\s*$', re.M)
UI_USE = re.compile(r"(?<![\w.])(?:[A-Za-z_]\w*\.)?([A-Z]\w*)\s*\{")
API_USE = re.compile(r"\bapi\.([A-Za-z_]\w*)")
API_NEW = "pluginBarApiComponent.createObject("
QTOBJECT = {"destroy", "objectName", "objectNameChanged", "toString", "destroyed"}


def read_text(path):
    try:
        with open(path, errors="replace") as f:
            return f.read()
    except OSError:
        return None


def shell_api():
    """The installed shell's Ui types (its shell/Ui/qmldir) and PluginBarApi
    members (properties, functions, signals): None for what it does not have
    (omarchy-mac: no PluginBarApi), so nothing is checked against it."""
    ui = os.path.join(omarchy_path(), "shell/Ui")
    qmldir = read_text(os.path.join(ui, "qmldir"))
    types = None if qmldir is None else set(re.findall(r"^([A-Z]\w*)\s+\d", qmldir, re.M))
    api = read_text(os.path.join(ui, "PluginBarApi.qml"))
    members = None
    if api is not None:
        members = set(re.findall(r"^\s*(?:(?:required|readonly|default)\s+)*property\s+\S+\s+(\w+)", api, re.M))
        members |= {m + "Changed" for m in members}
        members |= set(re.findall(r"^\s*function\s+(\w+)\s*\(", api, re.M))
        members |= set(re.findall(r"^\s*signal\s+(\w+)", api, re.M)) | QTOBJECT
    return types, members


def shell_sum():
    """What the copies are checked against besides the plugins: Ui's qmldir
    and PluginBarApi.qml (a change there checks the copies again)."""
    h = hashlib.sha256()
    for name in ("qmldir", "PluginBarApi.qml"):
        h.update(name.encode() + b"\0" + (read_text(os.path.join(omarchy_path(), "shell/Ui", name)) or "").encode())
    return h.hexdigest()[:16]


def flat_block(text, start):
    """The object literal that starts at the first { from start, with the
    literals inside it taken out (its own keys stay)."""
    i = text.find("{", start)
    if i < 0:
        return ""
    depth, j = 0, i
    while j < len(text):
        depth += {"{": 1, "}": -1}.get(text[j], 0)
        if depth == 0:
            break
        j += 1
    inner = text[i + 1:j]
    while True:
        out = re.sub(r"\{[^{}]*\}", "", inner)
        if out == inner:
            return out
        inner = out


def unloadable(tree, known=()):
    """What the copy's QML names that the installed shell lacks: Ui types
    (in a file that imports qs.Ui; the copy's own files and inline components
    are its own) and members of PluginBarApi it reads or sets, or hands to a
    new one. A list of "file: what" lines; empty when it fits."""
    types, members = shell_api()
    known = KNOWN_UI | set(known or ())
    out = []
    for rel in sorted(tree):
        if not rel.endswith(".qml") or tree[rel] is None:
            continue
        code = re.sub(r"/\*.*?\*/", "", tree[rel].decode("utf-8", "replace"), flags=re.S)
        code = re.sub(r"(?m)^\s*//.*$", "", code)
        if types is not None and UI_IMPORT.search(code):
            here = os.path.dirname(rel)
            own = {os.path.basename(r)[:-4] for r in tree if r.endswith(".qml") and os.path.dirname(r) == here}
            own |= set(re.findall(r"^\s*component\s+(\w+)\s*:", code, re.M))
            for t in sorted(set(UI_USE.findall(code)) & known - types - own):
                out.append(f"{rel}: {t} (no such Ui type in this Omarchy)")
        if members is not None:
            used = set(API_USE.findall(code))
            at = code.find(API_NEW)
            while at >= 0:
                used |= set(re.findall(r"(?:^|,)\s*([A-Za-z_]\w*)\s*:", flat_block(code, at + len(API_NEW))))
                at = code.find(API_NEW, at + 1)
            for m in sorted(used - members):
                out.append(f"{rel}: PluginBarApi.{m} (not in this Omarchy's bar API)")
    return out


def lacking(gaps):
    """unloadable()'s lines, short: the names only."""
    return ", ".join(sorted({g.split(": ", 1)[-1].split(" (")[0] for g in gaps}))


# ---- the three-way merge ----

def same_manifest(a, b):
    try:
        return a is not None and b is not None and json.loads(a) == json.loads(b)
    except ValueError:
        return a == b


def merge_manifest(base, ours, theirs):
    """Key by key: each side's own changes; None when a key changed on both."""
    try:
        b, o, t = json.loads(base), json.loads(ours), json.loads(theirs)
    except ValueError:
        return None
    out = {}
    for k in list(o) + [k for k in t if k not in o]:
        bv, ov, tv = b.get(k, KeyError), o.get(k, KeyError), t.get(k, KeyError)
        v = tv if ov == bv else ov if tv == bv or ov == tv else None
        if v is None and not (ov == bv or tv == bv or ov == tv):
            return None
        if v is not KeyError:
            out[k] = v
    return dump(out)


def merge_file(c, rel, base, ours, theirs):
    """git merge-file: (merged, None) or (None, the file with both sides marked)."""
    try:
        texts = [x.decode("utf-8") for x in (ours, base, theirs)]
    except UnicodeDecodeError:
        return None, None
    with tempfile.TemporaryDirectory() as d:
        paths = []
        for n, t in zip(("ours", "base", "theirs"), texts):
            p = os.path.join(d, n)
            with open(p, "w", encoding="utf-8") as f:
                f.write(t)
            paths.append(p)
        try:
            r = subprocess.run(["git", "merge-file", "-p", "-L", "your copy", "-L", "OmacVM's last",
                                "-L", "Omarchy's new with OmacVM's patch"] + paths, capture_output=True)
        except OSError:
            raise Stop("conflict", f"your edits in {rel} need git to merge, and it is not installed")
        if r.returncode == 0:
            return r.stdout, None
        if r.returncode > 0 and r.returncode < 128:
            return None, r.stdout
        raise Stop("conflict", f"git merge-file failed on {rel}: {r.stderr.decode(errors='replace').strip()}")


def merge(c, base, ours, theirs):
    """The copy's new files (None: removed), the files with your edits that
    stay, and the files that conflict (with both sides marked)."""
    out, edits, conflicts = {}, [], {}
    for rel in sorted(set(base) | set(ours) | set(theirs)):
        b, o, t = base.get(rel), ours.get(rel), theirs.get(rel)
        if rel == "manifest.json" and o is not None and t is not None:
            if same_manifest(o, t) or same_manifest(t, b):
                out[rel] = o
                if not same_manifest(o, t):
                    edits.append(rel)
                continue
            if same_manifest(o, b):
                out[rel] = t
                continue
            m = merge_manifest(b, o, t) if b is not None else None
            if m is None:
                conflicts[rel] = None
            else:
                out[rel], edits = m, edits + [rel]
            continue
        if o == t:
            out[rel] = o
        elif o == b:
            out[rel] = t
        elif t == b:
            out[rel] = o
        elif None in (b, o, t):
            conflicts[rel] = None   # removed on one side, changed on the other
            continue
        else:
            merged, marked = merge_file(c, rel, b, o, t)
            if merged is None:
                conflicts[rel] = marked
                continue
            out[rel] = merged
        if out[rel] != t:
            edits.append(rel)
    return {k: v for k, v in out.items() if v is not None}, edits, conflicts


# ---- state ----

def load_state(c):
    try:
        with open(c.state_file("state.json")) as f:
            s = json.load(f)
        return s if isinstance(s, dict) else None
    except (OSError, ValueError):
        return None


def save_state(c, s):
    os.makedirs(c.state, exist_ok=True)
    write_file(c.state_file("state.json"), dump(s))


def now():
    return datetime.datetime.now().strftime("%Y-%m-%d %H:%M")


# ---- applying a change, and taking it back ----

def apply(c, ours_raw, result, stock_entry):
    """Writes the changed files, each one's old bytes first into pending/."""
    pend = c.state_file("pending")
    if os.path.isdir(pend):
        shutil.rmtree(pend)
    os.makedirs(os.path.join(pend, "old"))
    journal = {"changed": [], "added": []}
    new = dict(result)
    new[c.entry + BACKUP] = stock_entry
    raw = dict(ours_raw)
    for rel in sorted(set(raw) | set(new)):
        o, n = raw.get(rel), new.get(rel)
        if n is not None and o is not None and normalize(rel, o) == n:
            continue
        if o is None and n is None:
            continue
        if o is not None:
            write_file(os.path.join(pend, "old", rel), o)
            journal["changed"].append(rel)
        else:
            journal["added"].append(rel)
    write_file(os.path.join(pend, "journal.json"), dump(journal))
    for rel in journal["changed"] + journal["added"]:
        p = os.path.join(c.dir, rel)
        if new.get(rel) is None:
            os.unlink(p)
        else:
            write_file(p, new[rel])
    prune_dirs(c.dir)
    return journal["changed"] + journal["added"]


def roll_back(c):
    """Puts back what apply() changed (also after a refresh that was cut short)."""
    pend = c.state_file("pending")
    try:
        with open(os.path.join(pend, "journal.json")) as f:
            j = json.load(f)
    except (OSError, ValueError):
        shutil.rmtree(pend, ignore_errors=True)
        return False
    for rel in j.get("added", []):
        try:
            os.unlink(os.path.join(c.dir, rel))
        except FileNotFoundError:
            pass
    for rel in j.get("changed", []):
        with open(os.path.join(pend, "old", rel), "rb") as f:
            write_file(os.path.join(c.dir, rel), f.read())
    prune_dirs(c.dir)
    shutil.rmtree(pend, ignore_errors=True)
    return True


def prune_dirs(top):
    for root, dirs, names in os.walk(top, topdown=False):
        if root != top and not dirs and not names:
            try:
                os.rmdir(root)
            except OSError:
                pass


def raw_tree(c):
    """The copy's files as they are on disk (the old bytes apply() keeps),
    plus the unpatched backup of its entry file."""
    tree = {}
    for root, dirs, names in os.walk(c.dir, followlinks=True):
        dirs[:] = [d for d in dirs if not d.startswith(".")]
        for n in names:
            rel = os.path.relpath(os.path.join(root, n), c.dir)
            if n.startswith(".") or n.endswith(".omacvm-tmp") or (n.endswith(BACKUP) and rel != c.entry + BACKUP):
                continue
            try:
                with open(os.path.join(root, n), "rb") as f:
                    tree[rel] = f.read()
            except OSError:
                pass
    return tree


# ---- the shell ----

def run(cmd, timeout=30, errors=False):
    """(exit code, stdout); with errors=True stderr follows stdout (a
    command that says why it failed says it there)."""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        out = r.stdout.strip()
        if errors and r.stderr.strip():
            out = f"{out}\n{r.stderr.strip()}".strip()
        return r.returncode, out
    except subprocess.TimeoutExpired:
        return 1, f"no answer in {timeout} s" if errors else ""
    except OSError as e:
        return 1, str(e) if errors else ""


def shell_up():
    return run(["omarchy-shell", "shell", "ping"], 10)[0] == 0


def last_line(text):
    """An answer of the shell: in a C locale qs prints Qt's locale warning first."""
    lines = text.splitlines()
    return lines[-1].strip() if lines else ""


def quickshell_runs():
    """A shell of this user runs (answering or not)."""
    return run(["pgrep", "-u", str(os.getuid()), "-x", "quickshell"], 5)[0] == 0


def session_locked(wait=0):
    """Omarchy's lock screen is up or on its way: its lock status, read at the
    call (requested, sessionLocked or secure). Not isLocked: with Quickshell
    0.3.2 and older it answers true after the first unlock until the shell
    restarts (omarchy-mac#738), and the copies would never follow again.
    A shell that runs but does not answer (starting, reloading) counts as
    locked once WAIT seconds are up, as in OmacVM's guest/session-lock.sh: a
    write then could reload its lock screen without the password field. No
    shell: not locked."""
    deadline = time.monotonic() + wait
    while not shell_up():
        if not quickshell_runs():
            return False
        if time.monotonic() >= deadline:
            return True
        time.sleep(1)
    try:
        s = json.loads(last_line(run(["omarchy-shell", "lock", "status"], 10)[1]))
        return any(s.get(k) is True for k in ("requested", "sessionLocked", "secure"))
    except (ValueError, AttributeError):   # an Omarchy without the status call
        return last_line(run(["omarchy-shell", "lock", "isLocked"], 10)[1]) == "true"


def bar_answers():
    """Omanotch's bar is the one loaded: it answers on its IPC target."""
    rc, out = run(["omarchy-shell", "notchbar", "state"], 10)
    try:
        return rc == 0 and isinstance(json.loads(out).get("bars"), list)
    except (ValueError, AttributeError):
        return False


def shell_logs():
    top = os.path.join(RUNTIME, "quickshell/by-id")
    try:
        return {os.path.join(top, d, "log.log") for d in os.listdir(top)}
    except OSError:
        return set()


# Errors a copy's QML raises while the shell loads it. Binding loops and other
# warnings are no refusal (Omarchy's own bar has some).
ERROR = re.compile(r"TypeError|ReferenceError|SyntaxError|is not a type|is not installed|is not defined|"
                   r"Cannot assign|Unable to assign|Cannot read property|unavailable|[Ff]ailed to load|not found|"
                   r"Expected token|Unexpected token|Non-existent attached object|Invalid property assignment|"
                   r"Property value set multiple times|No such file or directory|Error:|^\S+ \S+\s+ERROR")
ENTRY = re.compile(r"^\d{4}-\d\d-\d\d \d")


def log_entries(text):
    """The shell log's entries: a dated line with the lines under it."""
    out = []
    for line in text.splitlines():
        if ENTRY.match(line) or not out:
            out.append(line)
        else:
            out[-1] += "\n" + line
    return out


LATER = "later"


def clear_qml_cache():
    """Quickshell's compiled QML goes before each restart here. A file written
    while the shell compiled the one before it can leave that older code under
    the new file's time: on a VM set up with 3.1.11 the patch never loaded (the
    clone's code from before it, "Required property ... was not initialized"),
    also after restarts, until this cache went. The shell compiles again."""
    time.sleep(2)   # a compile the change set off ends first
    shutil.rmtree(QML_CACHE, ignore_errors=True)


def restart_and_check(copies, must_answer=()):
    """Restarts the shell. The copies that did not load -> why; None when the
    shell did not come back at all; LATER when it did not restart (the session
    got locked in the meantime: Omarchy refuses then). A copy in MUST_ANSWER
    (back in use after Omarchy's own) must answer on its IPC target."""
    answered = any(c.ipc for c in copies) and bar_answers()
    clear_qml_cache()
    before = shell_logs()
    t0 = time.time()
    run(["omarchy-restart-shell"], 90)
    while time.time() - t0 < 45 and not shell_up():
        time.sleep(1)
    if not shell_up():
        return None
    time.sleep(4)   # the plugins load after the shell answers
    logs = [p for p in shell_logs() - before if os.path.exists(p)]
    if not logs:
        return LATER   # still the shell from before: it never saw the new files
    # Every one, not only the newest: Omarchy 4.6's restart cover is a
    # Quickshell too, and its log is written after the shell's.
    entries = []
    for p in logs:
        with open(p, errors="replace") as f:
            entries += log_entries(f.read())
    bad = {}
    for c in copies:
        where = f"/plugins/{os.path.basename(c.dir)}/"
        lines = [e for e in entries if where in e and ERROR.search(e) and "Binding loop" not in e]
        if lines:
            # From the copy's own path on: "Bar.qml[14:-1]: ReferenceError: ..."
            e = " ".join(lines[0].split())
            bad[c.name] = e[e.index(where) + len(where):][:160]
        elif c.ipc and (answered or c.name in must_answer):
            # Answered before: must answer again (a few tries: the bar loads last).
            if not any(bar_answers() or time.sleep(2) for _ in range(5)):
                bad[c.name] = "the bar did not load (no answer on its notchbar IPC target)"
    return bad


def recolor(c):
    """shell-colors.py's import in the copy's new files (Qt 6.12, #376)."""
    if os.path.exists(SHELL_COLORS):
        run([sys.executable, SHELL_COLORS, c.dir], 60)


# ---- one copy ----

def same_copy(ours, theirs):
    """The copy is what OmacVM makes now (manifest.json by its content)."""
    if set(ours) != set(theirs):
        return False
    return all(same_manifest(ours[r], theirs[r]) if r == "manifest.json" else ours[r] == theirs[r] for r in ours)


def backup_dir(c, tag="before-3.1.13"):
    """Where a copy goes before it is made new (one from before OmacVM kept a
    record, or one that could not load on this Omarchy): beside it, hidden
    (Omarchy loads no plugin from a dot folder)."""
    base = os.path.join(PLUGINS, f".{os.path.basename(c.dir)}.{tag}")
    path, n = base, 1
    while os.path.exists(path):
        n += 1
        path = f"{base}-{n}"
    return path


def stale_of(c, ours, s):
    """What the copy as it is names that this shell lacks (unloadable)."""
    return unloadable(ours, (s or {}).get("ui") or ()) if ours else []


STRAY = re.compile(r"\.qml\.(?:bak|orig)\b[^/]*$")


def stray_files(ours, base, theirs):
    """Files of the copy that neither OmacVM's last nor Omarchy's new has and
    that only a stopgap puts there: a Ui type's file this shell lacks (#877:
    Omarchy 4.5's ScreenMoveRemap.qml) and backups of its QML (Bar.qml.bak.*)."""
    types = shell_api()[0]
    out = []
    for rel in ours:
        if rel in base or rel in theirs:
            continue
        name = os.path.basename(rel)
        ui = name.endswith(".qml") and types is not None and name[:-4] in KNOWN_UI and name[:-4] not in types
        if ui or STRAY.search(name):
            out.append(rel)
    return sorted(out)


def plan(c, install):
    """What to do with one copy: None (nothing), a dict for apply(), or Stop
    (its stale: what the copy as it is names that this shell lacks)."""
    s = load_state(c)
    if os.path.isdir(c.state_file("pending")):
        roll_back(c)   # a refresh that was cut short
    sd = stock_dir(c.source)
    if sd is None:
        raise Stop("misfit", f"Omarchy's {c.source} plugin is not installed")
    stock = read_tree(sd)
    stock_sum, patch_sum, api_sum = tree_sum(stock), c.patch_sum(), shell_sum()
    fresh = False
    if not os.path.isfile(os.path.join(c.dir, c.entry)):
        if not install:
            raise Stop("missing", f"{show(c.dir)} is gone: Omarchy's own {c.name} is in use (repair Omanotch to make it again)")
        out = run(["omarchy-plugin-clone", c.source], 60, errors=True)[1]
        if not os.path.isfile(os.path.join(c.dir, c.entry)):
            # Its reason is on stderr (omarchy-plugin-clone's fail()), the last line.
            raise Stop("missing", f"omarchy plugin clone {c.source} made no copy ({last_line(out)[:160]})")
        s, fresh = None, True   # a new copy: anything kept was about another one
    if (s and s.get("result") == "current" and not s.get("inactive")
            and (s.get("stock"), s.get("patch"), s.get("shell")) == (stock_sum, patch_sum, api_sum)):
        return None
    ours_raw = raw_tree(c)
    ours = read_tree(c.dir)
    tried = {"stock": stock_sum, "patch": patch_sum, "copy": tree_sum(ours), "shell": api_sum}
    if s and s.get("result") in ("conflict", "misfit", "rolled-back") and s.get("tried") == tried:
        e = Stop(s["result"], s.get("why", ""), s.get("files", []), tried)
        e.stale = stale_of(c, ours, s)
        raise e
    backup, remade, strays = False, [], []
    try:
        theirs = expected(c, stock)
        gaps = unloadable(theirs, s.get("ui") if s else ())
        if gaps:
            raise Stop("misfit", f"OmacVM's patch on Omarchy's {c.name} names what this Omarchy lacks: {lacking(gaps)}")
        written = s and not fresh and os.path.isdir(c.state_file("written"))
        stale = [] if fresh else stale_of(c, ours, s)
        if written:
            base = read_tree(c.state_file("written"))
            # Files a stopgap put in the copy (#877: Omarchy 4.5's
            # ScreenMoveRemap.qml copied in, Bar.qml.bak.*): out, with the
            # folder kept beside it.
            strays = stray_files(ours, base, theirs)
            mine = {rel: v for rel, v in ours.items() if rel not in strays}
            result, edits, conflicts = merge(c, base, mine, theirs)
            if conflicts and not stale:
                write_tree(c.state_file("conflict"), {rel: m for rel, m in conflicts.items() if m is not None})
                raise Stop("conflict", "your edits overlap Omarchy's changes in " + ", ".join(sorted(conflicts)), sorted(conflicts))
            # Your edits merged, but the copy names what this shell lacks:
            # made new (below); also when they overlap and it could not load.
            stale = (stale if conflicts else []) or unloadable(result, s.get("ui"))
        if stale or not written:
            # No record (just cloned, or a copy from before OmacVM kept one,
            # 3.1.11 and older), or a copy that cannot load on this Omarchy
            # (#877: names what it lacks, also with your edits merged in): it
            # becomes what OmacVM makes now, and that is the record from here
            # on. One that differs from what OmacVM wrote (your edits, an
            # older Omarchy or patch, files of your own) is kept whole beside
            # it first (follow()).
            result, edits, remade = dict(theirs), [], stale
            if same_manifest(ours.get("manifest.json"), theirs["manifest.json"]):
                result["manifest.json"] = ours["manifest.json"]
            backup = not fresh and not same_copy(ours, base if written else theirs)
        else:
            backup = bool(strays)
    except Stop as e:
        e.tried = tried
        e.stale = stale_of(c, ours, s)
        raise
    return {"result": result, "theirs": theirs, "edits": edits, "ours_raw": ours_raw,
            "stock_entry": stock[c.entry], "tried": tried, "backup": backup, "remade": remade,
            "strays": strays, "inactive": bool(s and s.get("inactive")),
            "changed": tree_sum(result) != tree_sum(ours)
            or normalize(c.entry + BACKUP, ours_raw.get(c.entry + BACKUP)) != stock[c.entry]}


def commit(c, p, updated):
    write_tree(c.state_file("written"), p["theirs"])
    shutil.rmtree(c.state_file("pending"), ignore_errors=True)
    shutil.rmtree(c.state_file("conflict"), ignore_errors=True)
    old = load_state(c) or {}
    s = {"result": "current", "stock": p["tried"]["stock"], "patch": p["tried"]["patch"],
         "shell": p["tried"]["shell"], "ui": sorted(shell_api()[0] or ()),
         "edits": p["edits"], "updated": now() if updated else old.get("updated", "")}
    if p.get("backup_path") or old.get("backup"):
        s["backup"], s["backup_at"] = (p["backup_path"], now()) if p.get("backup_path") else (old["backup"], old.get("backup_at", ""))
    save_state(c, s)


def stopped(c, e):
    s = load_state(c) or {}
    s.update({"result": e.result, "why": e.why, "files": e.files, "tried": e.tried, "at": now()})
    save_state(c, s)


def show(path):
    return "~" + path[len(HOME):] if path.startswith(HOME + "/") else path


# ---- Omarchy's own plugin in place of a copy that cannot be used (#877) ----

def enable(plugin_id, bar):
    """Omarchy's switch to a plugin: `omarchy plugin enable` (4.5 and newer:
    a built-in one takes its copy's place, shell.json), else omarchy-mac's
    omarchy-bar-use for a bar. (ok, why not)."""
    if which("omarchy-plugin-enable"):
        rc, out = run(["omarchy-plugin-enable", plugin_id], 30, errors=True)
    elif bar and which("omarchy-bar-use"):
        rc, out = run(["omarchy-bar-use", plugin_id], 30, errors=True)
    else:
        return False, "this Omarchy has no omarchy-plugin-enable"
    return rc == 0, last_line(out)[:160]


def notify(title, body):
    """A notification in the session (also from an SSH shell: its bus)."""
    env = dict(os.environ)
    env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path={RUNTIME}/bus")
    try:
        subprocess.run(["notify-send", "-a", "Omanotch", "-u", "normal", title, body],
                       env=env, capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        pass


def stock_bar_drawn():
    """Omarchy's bar shows: a layer surface in its namespace (omarchy-bar)."""
    for _ in range(10):
        rc, out = run(["hyprctl", "layers", "-j"], 10)
        if rc == 0 and '"namespace": "omarchy-bar"' in out.replace('":"', '": "'):
            return True
        time.sleep(1)
    return False


def use_stock(c, why):
    """Omarchy's own plugin in place of the copy (kept as it is, and in its
    record: inactive). True when it switched now (the shell restarts after)."""
    s = load_state(c) or {}
    if s.get("inactive"):
        return False
    ok, out = enable(c.source, c.ipc)
    if not ok:
        print(f"{c.title}: could not switch to Omarchy's own {c.name} ({out}): the copy stays in use")
        return False
    s.update(inactive=True, inactive_at=now())
    save_state(c, s)
    print(f"{c.title}: not in use: Omarchy's own {c.name} instead")
    notify(f"Omanotch: Omarchy's own {c.name} for now",
           f"Omanotch's {c.name} does not fit this Omarchy yet ({why[:160]}). "
           f"Omarchy's own {c.name} is back; Omanotch's comes back after Update VM in OmacVM.app once an update fits.")
    return True


def use_copy(c):
    """The copy back in use (its patch fits again). (ok, why not)."""
    return enable(f"{USER}.{c.name}", c.ipc)


def follow(install=False):
    """Every copy; one line each. 0: done, 1: one was rolled back, 3: the
    session is locked (nothing done: the service does it after the unlock).
    Omanotch's install gives a shell that does not answer yet 20 s: on a
    first install it stops without the bar copy. The service waits itself."""
    if session_locked(wait=20 if install else 0):
        print("copies: the session is locked: after the unlock")
        return 3
    todo, rc, swapped = [], 0, []
    for c in COPIES:
        if not install and load_state(c) is None and not os.path.isdir(c.dir):
            continue   # never set up here
        try:
            p = plan(c, install)
        except Stop as e:
            stopped(c, e)
            stale = getattr(e, "stale", [])
            print(f"{c.title}: kept as it is: {e.why}")
            if stale:
                print(f"{c.title}: cannot load on this Omarchy, it names what it lacks: {lacking(stale)}")
            # A copy whose patch does not fit is an older Omarchy's; one that
            # names what this shell lacks does not load: neither stays in use.
            if (e.result == "misfit" or stale) and os.path.isdir(c.dir) and use_stock(c, e.why if e.result == "misfit" else f"it names what this Omarchy lacks: {lacking(stale)}"):
                swapped.append(c)
            continue
        if p is None or not (p["changed"] or p["inactive"]):
            if p is not None:
                commit(c, p, updated=False)
            print(f"{c.title}: up to date")
            continue
        if p["backup"]:
            p["backup_path"] = backup_dir(c, "unloadable" if p["remade"] else "stopgap" if p["strays"] else "before-3.1.13")
            shutil.copytree(c.dir, p["backup_path"], symlinks=True)
        if p["changed"]:
            apply(c, p["ours_raw"], p["result"], p["stock_entry"])
            recolor(c)
        if p["inactive"]:
            ok, out = use_copy(c)
            if not ok:
                roll_back(c)
                if p.get("backup_path"):
                    shutil.rmtree(p["backup_path"], ignore_errors=True)
                print(f"{c.title}: fits again, but could not be switched on ({out}): Omarchy's own {c.name} stays")
                continue
        todo.append((c, p))
    if not todo:
        bar = COPIES[0]
        if swapped:
            restart_and_check([])
            if bar in swapped:
                print(f"{bar.title}: Omarchy's own bar " + ("shows" if stock_bar_drawn() else "does not show yet (see omacvm check)"))
            print("copies: the shell restarted")
        elif install and os.path.isfile(os.path.join(bar.dir, bar.entry)) and shell_up() and not bar_answers() \
                and not (load_state(bar) or {}).get("inactive"):
            # The copy is patched but the bar does not answer: the shell's
            # compiled QML from before the patch (above).
            restart_and_check([])
            print(f"{bar.title}: did not load: the shell restarted without its old compiled QML"
                  f" ({'it loads now' if bar_answers() else 'still not: another bar in use?'})")
        return rc
    bad = restart_and_check([c for c, _ in todo], must_answer={c.name for c, p in todo if p["inactive"]})
    if bad == LATER:
        for c, p in todo:
            roll_back(c)
            if p["inactive"]:
                enable(c.source, c.ipc)   # still Omarchy's own (its record says so)
            if p.get("backup_path"):
                shutil.rmtree(p["backup_path"], ignore_errors=True)
        print("copies: the shell did not restart (the session is locked?): after the unlock")
        return 3
    for c, p in todo:
        why = "the shell did not come back after the restart" if bad is None else bad.get(c.name)
        if why:
            roll_back(c)
            if p.get("backup_path"):
                shutil.rmtree(p["backup_path"], ignore_errors=True)   # the copy is that one again
            stopped(c, Stop("rolled-back", f"Omarchy's {c.name} with OmacVM's patch did not load ({why}): back as it was",
                            tried=p["tried"]))
            print(f"{c.title}: rolled back: {why}")
            rc = 1
            # Back as it was: the copy that did not fit stays out of use, and
            # one that does not load now either goes out of use.
            if p["inactive"]:
                enable(c.source, c.ipc)
            elif stale_of(c, read_tree(c.dir), load_state(c)) and use_stock(c, why):
                swapped.append(c)
        else:
            commit(c, p, updated=True)
            kept = f" (your edits kept: {', '.join(p['edits'])})" if p["edits"] else ""
            made = "; made new, as it could not load on this Omarchy" if p["remade"] \
                else f"; {', '.join(p['strays'])} taken out" if p["strays"] \
                else "; made new" if p.get("backup_path") else ""
            if p.get("backup_path"):
                made += f", the copy before is in {show(p['backup_path'])}"
            back = "; in use again" if p["inactive"] else ""
            print(f"{c.title}: follows Omarchy's {c.name}{kept}{made}{back}")
    if rc or swapped:
        restart_and_check([])
    if COPIES[0] in swapped:
        print(f"{COPIES[0].title}: Omarchy's own bar " + ("shows" if stock_bar_drawn() else "does not show yet (see omacvm check)"))
    print("copies: the shell restarted")
    return rc


# ---- waiting for a quiet moment (the service) ----

def pacman_busy():
    if not os.path.exists(PACMAN_LOCK):
        return False
    # A lock left behind by a pacman that died is not an update.
    return run(["pgrep", "-x", "pacman"], 5)[0] == 0


def wait_quiet(limit=4 * 3600):
    """pacman done, no `omarchy update` running (its lock), the shell up and
    the session unlocked. False after limit seconds."""
    end = time.time() + limit
    lock = os.path.join(RUNTIME, "omarchy-update.lock")
    while time.time() < end:
        if pacman_busy():
            time.sleep(3)
            continue
        if os.path.exists(lock):
            try:
                with open(lock) as f:
                    fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except OSError:
                time.sleep(3)
                continue
        if not shell_up() or session_locked():
            time.sleep(5)
            continue
        return True
    return False


def needs_work():
    """Anything for follow() to do (a cheap look, before waiting)."""
    for c in COPIES:
        s = load_state(c)
        if s is None:
            if os.path.isdir(c.dir):
                return True
            continue
        if os.path.isdir(c.state_file("pending")):
            return True
        sd = stock_dir(c.source)
        if sd is None or not os.path.isdir(c.dir):
            continue
        sums = (tree_sum(read_tree(sd)), c.patch_sum(), shell_sum())
        if s.get("result") == "current":
            # Also a change of the shell's Ui or bar API (#877), and a record
            # from before it kept that (it checks the copy once).
            if (s.get("stock"), s.get("patch"), s.get("shell")) != sums or s.get("inactive"):
                return True
        elif s.get("result") == "unknown":   # 3.1.12's: such a copy is made new now
            return True
        else:
            t = s.get("tried") or {}
            if (t.get("stock"), t.get("patch"), t.get("shell"), t.get("copy")) != sums + (tree_sum(read_tree(c.dir)),):
                return True
            # A copy that stayed as it is and is still in use (#877: 3.6.1
            # left a 4.5 copy in use on 4.6): Omarchy's own takes its place.
            if s.get("result") in ("misfit", "rolled-back", "conflict") and not s.get("inactive") \
                    and (s.get("result") == "misfit" or stale_of(c, read_tree(c.dir), s)):
                return True
    return False


def summary():
    """One line per copy when there is nothing to do: up to date only for a
    copy that is (#877: never for one that stayed as it is)."""
    lines = []
    for c in COPIES:
        s = load_state(c)
        if s is None:
            continue
        if s.get("result") == "current":
            lines.append(f"{c.title}: up to date")
        else:
            use = f"; Omarchy's own {c.name} is in use" if s.get("inactive") else ""
            lines.append(f"{c.title}: not updated ({s.get('result')}): {s.get('why', '')}{use}")
    return lines or ["copies: none set up"]


# ---- omacvm check ----

BACKUP_DAYS = 14


def backup_note(s):
    """The line about a copy made new: while its backup is there, for two weeks."""
    try:
        at = datetime.datetime.strptime(s.get("backup_at", ""), "%Y-%m-%d %H:%M")
    except ValueError:
        return False
    return os.path.isdir(s.get("backup", "")) and datetime.datetime.now() - at < datetime.timedelta(days=BACKUP_DAYS)


def check_lines():
    """(ok|warn, name, detail) for each copy Omanotch keeps."""
    out = []
    for c in COPIES:
        s = load_state(c)
        if s is None:
            if os.path.isdir(c.dir):
                out.append(("ok", c.title, "Omanotch's patch on Omarchy's; follows Omarchy's updates from the next login"))
            continue
        res = s.get("result")
        if res != "current" and s.get("inactive"):
            out.append(("warn", c.title, f"not in use, Omarchy's own {c.name} instead: {s.get('why')}. It comes back "
                                          "by itself after Update VM once an OmacVM update fits this Omarchy"))
            continue
        if res == "current":
            sd = stock_dir(c.source)
            if sd and (tree_sum(read_tree(sd)), c.patch_sum()) != (s.get("stock"), s.get("patch")):
                out.append(("ok", c.title, f"Omarchy's {c.name} changed: the copy follows when the session is unlocked, or at the next login"))
                continue
            if backup_note(s):
                out.append(("warn", c.title, f"made new from Omarchy's {c.name} on {s['backup_at'][:10]}; the copy before is "
                                              f"in {show(s['backup'])}, in case you had changed it (delete it to hide this)"))
                continue
            d = "follows Omarchy's updates" + (f" (last {s['updated']})" if s.get("updated") else "")
            if s.get("edits"):
                d += f"; your edits kept: {', '.join(s['edits'])}"
            out.append(("ok", c.title, d))
        elif res == "conflict":
            out.append(("warn", c.title, f"not updated, kept as it is: {s.get('why')} (both sides marked in {show(c.state_file('conflict'))})"))
        elif res == "unknown":   # 3.1.12's: made new at the next Update VM
            out.append(("ok", c.title, "made new from Omarchy's at the next Update VM"))
        elif res == "missing" and os.path.isfile(os.path.join(c.dir, c.entry)):
            out.append(("ok", c.title, "back: follows Omarchy's updates from the next login"))
        else:
            out.append(("warn", c.title, f"not updated: {s.get('why')}"))
    line = notch_workspaces_line()
    if line:
        out.append(line)
    return out


WORKSPACES = "widgets/Workspaces.qml"
MARK = "omarchy-notch-bar"   # the patch's mark in a patched file


def notch_workspaces_line():
    """Omarchy 4.5 (#760): the strip's workspaces come from the bar copy's own
    widget with the patch. A warn line when it is gone or has no patch (the
    strip then shows NOTCH's own block); None when all is well, or on a bar
    without 4.5's widget."""
    c = next(c for c in COPIES if c.name == "bar")
    sd = stock_dir(c.source)
    if not sd or not os.path.isdir(c.dir) or not os.path.isfile(os.path.join(sd, WORKSPACES)):
        return None
    try:
        with open(os.path.join(sd, c.entry), errors="replace") as f:
            if "  component WidgetPool: Item {\n" not in f.read():
                return None   # not Omarchy 4.5's bar
        with open(os.path.join(sd, WORKSPACES), "rb") as f:
            stock = f.read()
    except OSError:
        return None
    try:
        with open(os.path.join(c.dir, WORKSPACES), errors="replace") as f:
            mine = f.read()
    except OSError:
        mine = None
    if mine is not None and MARK in mine:
        return None
    patcher = dict(c.extras).get(WORKSPACES)
    try:
        fits = MARK.encode() in patch_text(c, stock, WORKSPACES, patcher)
    except Stop:
        fits = False
    what = "the strip shows the NOTCH output's own workspaces, not the display's"
    if not fits:
        return ("warn", "NOTCH workspaces", f"Omarchy changed its workspaces widget and OmacVM's patch does not fit it: {what}")
    why = "is gone" if mine is None else "has no Omanotch patch"
    return ("warn", "NOTCH workspaces", f"the bar copy's {WORKSPACES} {why}: {what}. "
                                        f"Delete ~/.config/omarchy/plugins/$USER.{c.name}, then repair Omanotch to make it again")


def main(argv):
    if argv[:1] == ["--in-use"] and len(argv) == 2:
        # 1 when copies.py put Omarchy's own plugin in its place (#877).
        c = next((c for c in COPIES if c.name == argv[1]), None)
        return 1 if c and (load_state(c) or {}).get("inactive") else 0
    if argv[:1] == ["--check"]:
        for st, name, d in check_lines():
            print(f"{st}\t{name}\t{d}")
        return 0
    # One at a time (install.sh, the service), but the service waits for a
    # quiet moment without the lock: Omanotch's install (Update VM) would
    # wait for that, up to 12 hours.
    os.makedirs(STATE, exist_ok=True)

    def follow_alone(install=False):
        with open(os.path.join(STATE, ".lock"), "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            return follow(install=install)
    if "--wait" not in argv:
        return follow_alone(install="--install" in argv)
    if not needs_work():
        print("\n".join(summary()))
        return 0
    for _ in range(3):
        if not wait_quiet():
            break
        if follow_alone() != 3:
            return 0   # a copy that went back is in its record (omacvm check), not a failed service

    print("copies: no quiet moment (an update or the lock screen): at the next login")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
