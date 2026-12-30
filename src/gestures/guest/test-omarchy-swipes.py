#!/usr/bin/env python3
"""Offline test of omacvm_gestures.lua (Omarchy 4.6's own gestures give way to a later
line for the same swipe): Omarchy 4.6's real config files run in Lua with OmacVM's, and
with the Mission Control plugin's own Lua after them, as the shell loads it, against a
made-up hl and require that do as Hyprland's (TrackpadGestures.cpp and the Lua config's
ConfigManager.cpp, the same in 0.56.2 to 0.57.2). Omarchy's own migration, which switches
its gestures off for who had some, runs as it is. For each config: what a swipe does, no
config error where there was none, and the gestures daemon's reader
(Swipe out to macOS, omacvm check) says the same.
  LUA=/path/to/lua test-omarchy-swipes.py [omacvm-gestures]
Needs a Lua (5.4 or 5.5; CI's guest job builds one), else it says skip."""
import importlib.machinery
import importlib.util
import itertools
import os
import shutil
import subprocess
import sys
import tempfile
import types

HERE = os.path.dirname(os.path.abspath(__file__))
LUA = os.environ.get("LUA") or shutil.which("lua")
if not LUA:
    print("skip Omarchy 4.6's own swipes and OmacVM's (no lua; LUA=path)")
    sys.exit(0)


class _Codes:
    def __getattr__(self, name):
        return hash(name) & 0xffff


evdev = types.ModuleType("evdev")
evdev.AbsInfo = evdev.UInput = object
evdev.ecodes = _Codes()
sys.modules["evdev"] = evdev
loader = importlib.machinery.SourceFileLoader("omacvm_gestures_daemon", sys.argv[1] if len(sys.argv) > 1 else f"{HERE}/omacvm-gestures")
sys.dont_write_bytecode = True
g = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(g)

fails = 0


def check(cond, what):
    global fails
    print(("ok   " if cond else "FAIL ") + what)
    fails += not cond


MODEL = r'''
local AXIS = { up = "vertical", down = "vertical", vertical = "vertical", left = "horizontal", right = "horizontal",
               horizontal = "horizontal", swipe = "swipe" }
local SHORT = { l = "left", r = "right", u = "up", d = "down", horiz = "horizontal", vert = "vertical" }
local list, errors, did = {}, {}, nil
local any = setmetatable({}, { __index = function(t) return t end, __call = function(t) return t end })
local dsp = setmetatable({
  focus = function(t) return t.workspace and "focus" .. t.workspace:sub(2) or "other" end,
  window = setmetatable({ move = function(t) return t.workspace and "move" .. t.workspace:sub(2) or "other" end },
    { __index = function() return any end }),
}, { __index = function() return any end })
local function none() return {} end
-- Where Hyprland says an error is: the Lua line that called the C function (also a tail call's: it stays on the stack there).
local gesture
local function refused(text)
  for level = 2, 9 do
    local f = debug.getinfo(level, "Slft")
    if f and f.func == gesture then
      local by = debug.getinfo(level + 1, "Sl")
      errors[#errors + 1] = (f.istailcall and "a wrapper" or by.source:gsub("^@.*/", "") .. ":" .. by.currentline) .. ": " .. text; return
    end
  end
end
hl = setmetatable({ dsp = dsp, get_monitors = none, get_windows = none, get_config = function() end, get_current_submap = function() end, dispatch = function(d) did = type(d) == "string" and d or "other" end, gesture = function(g)
  local way = type(g) == "table" and tostring(g.direction):lower()
  way = SHORT[way] or way
  if not AXIS[way] then refused("hl.gesture: invalid"); return end
  local t, mods = { fingers = g.fingers, direction = way, scale = g.scale, action = g.action }, g.mods or ""
  if t.action == "unset" then
    for i, o in ipairs(list) do
      if o.fingers == t.fingers and o.direction == t.direction and o.mods == mods and o.scale == (t.scale or 1) then
        table.remove(list, i); return
      end
    end
    refused("Can't remove a non-existent gesture"); return
  end
  local axis = AXIS[t.direction]
  for _, o in ipairs(list) do
    if o.fingers == t.fingers and o.mods == mods and
        (o.direction == axis or o.direction == t.direction or (axis ~= "swipe" and o.direction == "swipe")) then
      refused(("Gesture will be overshadowed by a previous gesture. Previous %s shadows new %s"):format(o.direction, t.direction)); return
    end
  end
  list[#list + 1] = { fingers = t.fingers, direction = t.direction, mods = mods, scale = t.scale or 1, action = t.action }
end }, { __index = function() return any end })
gesture = hl.gesture
o = any
-- Omarchy's other files are not here: they load as nothing.
table.insert(package.searchers, function(name) if name:find("^default%.") or name:find("^omarchy%.") then return function() return any end end end)
-- Hyprland's require: an error inside a module is a config error and the rest goes on; only a module that is not there raises.
local lua_require = require
require = function(name)
  local ok, back = pcall(lua_require, name)
  if ok then return back end
  if tostring(back):find("module '" .. name .. "' not found", 1, true) == 1 then error(back, 0) end
  errors[#errors + 1] = "require: " .. tostring(back); package.loaded[name] = {}
  return {}
end
local ok, why = pcall(dofile, os.getenv("HOME") .. "/.config/hypr/hyprland.lua")
print("end = " .. tostring(REACHED_THE_END))
if not ok then errors[#errors + 1] = why end
local function swipe(fingers, way)
  for _, o in ipairs(list) do
    if o.fingers == fingers and o.mods == "" and (o.direction == AXIS[way] or o.direction == way or o.direction == "swipe") then
      if type(o.action) == "string" then return o.action end
      if type(o.action) == "table" then return "mission" end   -- the plugin's: it follows the fingers
      did = "other"; if type(o.action) == "function" then o.action() end
      return did
    end
  end
  return "nothing"
end
local function say(when)
  for _, s in ipairs({ "3 left", "3 right", "4 left", "4 right", "3 up", "3 down", "4 up", "4 down" }) do
    local n, way = s:match("(%d) (%a+)")
    print(when .. s .. " = " .. swipe(tonumber(n), way))
  end
end
local plugin = os.getenv("PLUGIN")
if plugin then dofile(plugin) end
say("")
if plugin then
  local layer = { namespace = "mac-mission-control", monitor = { name = "Virtual-1" } }
  mac_mission_control.handlers.layer_opened(layer); say("open ")
  mac_mission_control.handlers.layer_closed(layer); say("closed ")
end
for _, e in ipairs(errors) do print("error " .. e:gsub("\n", " ")) end
'''
tmp = tempfile.mkdtemp()
O46 = os.path.join(HERE, "../../tests/omarchy-shell/omarchy-1b37ae97")
PLUGIN = os.path.join(HERE, "../../missioncontrol/plugin/mac.missioncontrol/hypr/mac-mission-control.lua")
HYPRLAND = open(f"{O46}/config/hypr/hyprland.lua").read()
INPUT = open(f"{O46}/config/hypr/input.lua").read()
OMARCHYS = open(f"{O46}/default/hypr/gestures.lua").read()
GIVES_WAY = open(f"{HERE}/omacvm_gestures.lua").read()
REQUIRE = 'require("default.hypr.omarchy")\n'
LOADS = subprocess.run(["bash", "-c", "eval \"$(grep '^LOADS=' install.sh)\" && echo \"$LOADS\""], cwd=HERE, capture_output=True, text=True).stdout
LINE = 'hl.gesture({ fingers = %d, direction = "horizontal", action = "workspace" })\n'
OURS = "-- OmacVM trackpad\n" + LINE % 3 + LINE % 4
OFF = "omarchy_default_gestures = false\n"
with open(f"{tmp}/model.lua", "w") as f:
    f.write(MODEL)
os.mkdir(f"{tmp}/bin")
with open(f"{tmp}/bin/sed", "w") as f:   # GNU sed's -i --follow-symlinks "Ni TEXT" FILE, the one call of the migration (a Mac has none)
    f.write("""#!/usr/bin/env python3
import sys
_, i, follow, script, path = sys.argv
assert (i, follow) == ("-i", "--follow-symlinks")
at, text = script.split("i ", 1)
lines = open(path).read().splitlines(True)
lines[int(at) - 1:int(at) - 1] = [text.replace("\\\\n", "\\n") + "\\n"]
open(path, "w").write("".join(lines))
""")
os.chmod(f"{tmp}/bin/sed", 0o755)
count = itertools.count()


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def run(input_lua=INPUT + OURS, below="", entry=HYPRLAND, omarchys=OMARCHYS, files=(), module=GIVES_WAY, loads=LOADS, mission=False,
        dev=False, migrate=False):
    """({"3 left": what, ...}, [config errors], what the daemon's reader says). OMARCHYS None:
    Omarchy 4.5 and older; MODULE None: no omacvm_gestures.lua; MIGRATE: Omarchy's own migration runs first."""
    home = f"{tmp}/{next(count)}"
    omarchy = f"{home}/.local/share/omarchy" if dev else f"{home}-omarchy"
    shutil.copytree(f"{O46}/default", f"{omarchy}/default")
    if omarchys is not None:
        write(f"{omarchy}/default/hypr/gestures.lua", omarchys)
    else:   # no such file, nothing that asks for it
        os.unlink(f"{omarchy}/default/hypr/gestures.lua")
        text = open(f"{omarchy}/default/hypr/omarchy.lua").read()
        write(f"{omarchy}/default/hypr/omarchy.lua", text.replace('require("default.hypr.gestures")', ""))
    hypr = f"{home}/.config/hypr"
    for name in ("monitors", "bindings", "looknfeel", "autostart"):
        write(f"{hypr}/{name}.lua", "")
    write(f"{hypr}/input.lua", input_lua)
    assert entry.count(REQUIRE) == 1
    write(f"{hypr}/hyprland.lua", entry.replace(REQUIRE, loads + REQUIRE) + below + "REACHED_THE_END = true\n")
    if module is not None:
        write(f"{hypr}/omacvm_gestures.lua", module)
    for name, text in files:
        write(f"{home}/{name}", text)
    env = {"HOME": home, "OMARCHY_PATH": omarchy}
    if migrate:
        subprocess.run(["bash", f"{O46}/migrations/1793179949.sh"], env={"HOME": home, "PATH": f"{tmp}/bin:{os.environ['PATH']}"},
                       check=True, capture_output=True)
    migrated = "\n" + OFF in open(f"{hypr}/hyprland.lua").read()
    if mission:
        env["PLUGIN"] = PLUGIN
    r = subprocess.run([LUA, f"{tmp}/model.lua"], env=env, capture_output=True, text=True)
    lines = r.stdout.splitlines() + r.stderr.splitlines()
    does = dict(ln.split(" = ", 1) for ln in lines if " = " in ln and not ln.startswith("error"))
    does["migrated"] = migrated
    said = g.sideways_swipes(home, omarchy)
    if said is not None:
        said = {f"{n} {way}": said.get(n, {}).get(way[0], ("nothing",))[0] for n in (3, 4) for way in ("left", "right")}
    shutil.rmtree(home)
    shutil.rmtree(omarchy, ignore_errors=True)
    return does, [ln for ln in lines if ln.startswith("error") or " = " not in ln], said


SWIPES = ("3 left", "3 right", "4 left", "4 right", "3 up", "3 down", "4 up", "4 down")
OMARCHY = "focus-1 focus+1 move-1 move+1 special other nothing fullscreen"   # 3 down: the menu
SPACES = "workspace workspace workspace workspace "


def case(what, want, errors=0, reads=True, at=None, **k):
    """WANT: what each of SWIPES does, in this order; ERRORS: how many config errors; AT: the places they name."""
    does, errs, said = run(**k)
    got = " ".join(does.get(w, "?") for w in SWIPES)
    good = got == want and len(errs) == errors and does.get("end") == "true"
    check(good, what + ("" if good else f": want {want}, got {got}; errors {errs}; end {does.get('end')}"))
    if at:
        named = [e.split(" ")[1].rstrip(":") for e in errs]
        check(named == at, "... each names the line that asked" + ("" if named == at else f": want {at}, got {errs}"))
    if reads:
        right = said == {w: does.get(w) for w in SWIPES[:4]}
        check(right, "... the daemon reads it so" + ("" if right else f": {said}"))
    return does


def gestures(n, action, *ways):
    return "".join(f'hl.gesture({{ fingers = {n}, direction = "{w}", action = {action} }})\n' for w in ways)


UNSET = {n: gestures(n, '"unset"', "left", "right") for n in (3, 4)}
FOCUS = "".join(gestures(3, f'function() hl.dispatch(hl.dsp.focus({{ direction = "{w[0]}" }})) end', w) for w in ("left", "right"))
DOWN = gestures(4, '"unset"', "down")
SUGGESTED = INPUT.replace("-- hl.gesture", "hl.gesture")   # what Omarchy's own comments in input.lua suggest
assert SUGGESTED.endswith(UNSET[3] + FOCUS)
FLAG = HYPRLAND.replace("-- " + OFF, OFF)

print("-- a VM new on Omarchy 4.6")
case("Omarchy's own files, no OmacVM: its own gestures", OMARCHY, input_lua=INPUT, module=None, loads="")
case("OmacVM's lines alone: no effect, Omarchy's come first", OMARCHY, module=None, loads="")
case("with omacvm_gestures.lua: 3 and 4 sideways switch workspaces, up and down stay Omarchy's", SPACES + "special other nothing fullscreen")
case("OmacVM's line for 4 commented out: Omarchy's 4 sideways", "workspace workspace move-1 move+1 special other nothing fullscreen",
     input_lua=INPUT + LINE % 3 + "-- " + LINE % 4)
case("no line of OmacVM's: all of Omarchy's", OMARCHY, input_lua=INPUT)
case("Omarchy from a checkout in the home (OMARCHY_PATH)", SPACES + "special other nothing fullscreen", dev=True)
case("Omarchy 4.5 and older: nothing to give way", SPACES + "nothing nothing nothing nothing", omarchys=None)

print("-- a VM updated from 4.5: Omarchy's own migration (its script)")
does = case("it counts OmacVM's lines as the person's and switches Omarchy's off: 3 and 4 sideways, no up and down",
            SPACES + "nothing nothing nothing nothing", migrate=True)
check(does["migrated"], "... with omarchy_default_gestures = false below OmacVM's load line")
case("... the same without omacvm_gestures.lua", SPACES + "nothing nothing nothing nothing", migrate=True, module=None, loads="")
does = case("only omacvm_gestures.lua there, no gesture line: nothing the migration counts", OMARCHY, input_lua=INPUT, migrate=True)
check(not does["migrated"], "... it changed nothing")
case("omarchy_default_gestures = false by hand", SPACES + "nothing nothing nothing nothing", entry=FLAG)

print("-- the person's own lines")
case("Omarchy's suggested edit (3 fingers move the focus), above OmacVM's 4", "other other workspace workspace special other nothing fullscreen",
     input_lua=SUGGESTED + LINE % 4)
case("... above both of OmacVM's lines (they were there first)", "other other workspace workspace special other nothing fullscreen", input_lua=SUGGESTED + OURS)
case("... in a file of theirs that loads later", "other other workspace workspace special other nothing fullscreen", input_lua=INPUT + LINE % 4,
     below='require("hypr.mine")\n', files=[(".config/hypr/mine.lua", UNSET[3] + FOCUS)])
case("... below OmacVM's line for 3: Hyprland refuses their two lines, as on 4.5; no error for the unset", SPACES + "special other nothing fullscreen",
     errors=2, input_lua=INPUT + OURS + UNSET[3] + FOCUS, reads=False)   # it reads "something else" too: no swipe out then
case("Omarchy's five unset by hand, above OmacVM's lines", SPACES + "special other nothing nothing", input_lua=INPUT + UNSET[3] + UNSET[4] + DOWN + OURS)
case("... below them (what helped before omacvm_gestures.lua)", SPACES + "special other nothing nothing", input_lua=INPUT + OURS + UNSET[3] + UNSET[4] + DOWN)
case("own lines, then an unset of them: it is theirs that goes", SPACES + "special other nothing fullscreen", input_lua=INPUT + FOCUS + UNSET[3] + OURS)
case("... twice: the second is an error, as without it", SPACES + "special other nothing fullscreen", errors=2, input_lua=INPUT + OURS + UNSET[3] * 2)
case("own lines without the unset win too", "other other workspace workspace special other nothing close",
     input_lua=INPUT + FOCUS + gestures(4, '"close"', "down") + LINE % 4)
case("other names for a way (l, r, d, vert)", "close close workspace workspace move move nothing close",
     input_lua=INPUT + gestures(3, '"close"', "l", "R") + LINE % 4 + gestures(4, '"close"', "d") + gestures(3, '"move"', "vert"))
case("4 fingers with SUPER held: another gesture", SPACES + "special other nothing fullscreen",
     input_lua=INPUT + OURS + 'hl.gesture({ fingers = 4, mods = "SUPER", direction = "down", action = "close" })\n')
BAD, AT = INPUT + OURS + 'hl.gesture("x")\nhl.gesture({ fingers = 3 })\n', len((INPUT + OURS).splitlines())
AT = [f"input.lua:{AT + 1}", f"input.lua:{AT + 2}"]
case("a line Hyprland cannot take: its own error, nothing else", SPACES + "special other nothing fullscreen", errors=2, at=AT, input_lua=BAD)
case("... the same without omacvm_gestures.lua", OMARCHY, errors=2, at=AT, input_lua=BAD, module=None, loads="", reads=False)
WAYS = (("mods = \"\"", 'hl.gesture({ fingers = 3, direction = "horizontal", mods = "", action = "close" })\n'),
        ("another name for hl", 'local h = hl\nh.gesture({ fingers = 3, direction = "horizontal", action = "close" })\n'),
        ("hl[\"gesture\"]", 'hl["gesture"]({ fingers = 3, direction = "horizontal", action = "close" })\n'),
        ("a file by a made-up name", 'loadfile(os.getenv("HOME") .. "/.config/hypr/" .. "own" .. ".lua")()\n'),
        ("a loop", 'for _, w in ipairs({ "left", "right" }) do hl.gesture({ fingers = 3, direction = w, action = "close" }) end\n'),
        ("a wrapped hl.gesture", 'local real = hl.gesture\nhl.gesture = function(t) if t.action ~= "none" then real(t) end end\n' + gestures(3, '"close"', "horizontal")))
for name, lua in WAYS:
    case(f"3 fingers of theirs, written as {name}", "close close workspace workspace special other nothing fullscreen", reads=False,
         input_lua=INPUT + lua + LINE % 4, files=[(".config/hypr/own.lua", gestures(3, '"close"', "horizontal"))])

print("-- Omarchy's file another way")
case("nothing in it counts (an if around it)", SPACES + "nothing nothing nothing nothing", omarchys='if os.getenv("NOPE") then\n' + OMARCHYS + "end\n", reads=False)
case("it returns at once", SPACES + "nothing nothing nothing nothing", omarchys="do return end\n" + OMARCHYS, reads=False)
case("its gestures through a helper", SPACES + "special other nothing fullscreen",
     omarchys="local function gesture(t) hl.gesture(t) end\n" + OMARCHYS.replace("\nhl.gesture(", "\ngesture("))
case("more of them: they stay", SPACES + "special other close fullscreen", omarchys=OMARCHYS + gestures(4, '"close"', "up"))
case("its 3 with a scale", SPACES + "special other nothing fullscreen", omarchys=OMARCHYS.replace("fingers = 3,", "fingers = 3, scale = 2,"))
case("its 3 as one horizontal swipe", SPACES + "special other nothing fullscreen", omarchys=UNSET[4][:0] + gestures(3, '"close"', "horizontal") +
     "".join(ln + "\n" for ln in OMARCHYS.splitlines() if "fingers = 3" not in ln or "up" in ln or "down" in ln))
HALF = OMARCHYS.replace("\nhl.gesture({ fingers = 4", '\nerror("broken")\nhl.gesture({ fingers = 4', 1)
assert HALF != OMARCHYS
case("one of its gestures is refused: its own error, the rest loads", SPACES + "special other nothing fullscreen", errors=1, at=["gestures.lua:1"],
     omarchys='hl.gesture("x")\n' + OMARCHYS)
case("it breaks off half way: its one error, the rest loads", SPACES + "special other nothing nothing", errors=1, omarchys=HALF)
case("... the same without omacvm_gestures.lua: one error", "focus-1 focus+1 workspace workspace special other nothing nothing", errors=1, omarchys=HALF,
     module=None, loads="", reads=False)
case("it is no Lua: its one error, OmacVM's lines work", SPACES + "nothing nothing nothing nothing", errors=1, omarchys=OMARCHYS + ")))\n", reads=False)

print("-- OmacVM's file")
case("gone, the line still there: Omarchy's own, no error", OMARCHY, module=None)
for name, line in (("a note behind it", LOADS.rstrip("\n") + " mine\n"), ("indented, other quotes", "  " + LOADS.replace('"', "'"))):
    case(f"gone, the line edited ({name}): the rest of hyprland.lua loads", OMARCHY, module=None, loads=line)
case("no Lua: one error, Omarchy's own", OMARCHY, errors=1, module="this is no Lua\n", reads=False)
case("it raises: one error, Omarchy's own", OMARCHY, errors=1, module='error("x")\n', reads=False)
case("loaded below Omarchy's: no effect, no error", OMARCHY, loads="", below=LOADS)

print("-- Mission Control (the plugin's own Lua): 4 up and down are its, 4 sideways page while it is open")
MISSION = "mission mission"
for what, want, paged, k in (
        ("Omarchy 4.6", SPACES + "special other ", True, {}), ("Omarchy 4.5", SPACES + "nothing nothing ", True, {"omarchys": None}),
        ("updated from 4.5", SPACES + "nothing nothing ", True, {"migrate": True}),
        ("OmacVM's line for 4 commented out", "workspace workspace move-1 move+1 special other ", False, {"input_lua": INPUT + LINE % 3 + "-- " + LINE % 4}),
        ("Omarchy's 4 down unset by hand", SPACES + "special other ", True, {"input_lua": INPUT + OURS + DOWN})):
    does = case(f"{what}: closed", want + MISSION, mission=True, **k)
    page = want.split()[:2] + (MISSION.split() if paged else want.split()[2:4]) + want.split()[4:] + MISSION.split()
    got = [does.get("open " + w) for w in SWIPES], [does.get("closed " + w) for w in SWIPES]
    check(got == (page, (want + MISSION).split()), f"... open: 4 sideways {'page' if paged else 'stay as they are'}; closed again: as before" +
          ("" if got == (page, (want + MISSION).split()) else f"; got {got}"))
does = case("without omacvm_gestures.lua on 4.6: 4 down stay full screen, 4 sideways take the window along", "focus-1 focus+1 move-1 move+1 special other mission fullscreen",
            mission=True, module=None, loads="")
case("the plugin on 3 fingers (its own setting): Omarchy's 3 up and down give way, 4 down stays", SPACES + "mission mission nothing fullscreen", mission=True,
     entry="mac_mission_control_config = { fingers = 3 }\n" + HYPRLAND)

# Any two pieces of a person's, above or below OmacVM's lines. The rule, asked the other way
# round: a swipe that any line outside Omarchy's file takes does just what it does without
# Omarchy's gestures (4.5); the others are Omarchy's own or unset; a config without an error
# has none with OmacVM's file.
PIECES = {"unset 3": UNSET[3], "unset 4": UNSET[4], "focus 3": FOCUS, "swipe 4": gestures(4, '"move"', "swipe"), "unset 4 left": gestures(4, '"unset"', "left"),
          "unset 3 horizontal": gestures(3, '"unset"', "horizontal"), "up 4": gestures(4, '"close"', "up"), "unset 4 down": DOWN, "": ""}
bad, runs = [], 0
for (a, b), above, mission in itertools.product(itertools.product(PIECES, PIECES), (False, True), (False, True)):
    if a == b and a:
        continue
    k = dict(input_lua=INPUT + (PIECES[a] + OURS if above else OURS + PIECES[a]), below=PIECES[b], mission=mission)
    (does, errs, said), (_, before, _), (older, _, _) = run(**k), run(module=None, loads="", **k), run(omarchys=None, **k)
    runs += 1
    label = f"{a or '-'} / {b or '-'}, {'above' if above else 'below'} OmacVM's lines, Mission Control {'on' if mission else 'off'}"
    if errs and not before:
        bad.append(f"{label}: {errs}, without OmacVM's file none")
    for w, own in zip(SWIPES, OMARCHY.split()):
        if does[w] != older[w] if older[w] != "nothing" else does[w] not in (own, "nothing"):
            bad.append(f"{label}: {w} {does[w]}, without Omarchy's gestures {older[w]}")
    if said is not None and any(said[w] not in (does[w], "other") for w in SWIPES[:4]):
        bad.append(f"{label}: read as {said}, does {does}")
for line in bad[:12]:
    print("     " + line)
check(not bad, f"{runs} configs of two pieces each: a later line wins, no new error ({len(bad)} wrong)")
shutil.rmtree(tmp)
sys.exit(1 if fails else 0)
