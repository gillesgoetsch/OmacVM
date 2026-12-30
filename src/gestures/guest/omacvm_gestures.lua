-- OmacVM trackpad: a gesture line that comes after Omarchy's own wins over it.
-- Omarchy 4.6 sets touchpad gestures of its own (default/hypr/gestures.lua) before
-- your files load, and Hyprland keeps the first for a swipe. So OmacVM's two lines in
-- input.lua (3 and 4 fingers left and right switch workspaces and follow the fingers),
-- Mission Control's 4 fingers up and down, and a line of yours would count for nothing.
-- Here Omarchy's gesture goes when a later line asks for the same fingers and way;
-- every other one of Omarchy's stays as it ships them. To keep Omarchy's left and right
-- for a count, put -- in front of OmacVM's line for it in input.lua.
-- hyprland.lua loads this above Omarchy's defaults. Nothing happens with
-- omarchy_default_gestures = false, nor before Omarchy 4.6. Written by OmacVM
-- (src/gestures/guest); the gestures daemon reads the config by the same rule.
local GESTURES = "default.hypr.gestures"
local WAYS = { left = "L", l = "L", right = "R", r = "R", horizontal = "LR", horiz = "LR", up = "U", u = "U", top = "U", t = "U",
               down = "D", d = "D", bottom = "D", b = "D", vertical = "UD", vert = "UD", swipe = "LRUD" }

local function way(g) return WAYS[tostring(g.direction):lower()] end

-- Runs in place of Omarchy's file when Omarchy's defaults ask for it, and loads it.
package.preload[GESTURES] = function()
  package.preload[GESTURES] = nil
  local set, omarchys, loading = hl.gesture, {}, true

  local function note(g)
    local old = { way = way(g), unset = {} }
    for k, v in pairs(g) do old.unset[k] = v end
    old.unset.action = "unset"
    omarchys[#omarchys + 1] = old
  end

  -- Takes out those of Omarchy's that NEW asks for. "gone": one a wider line took out
  -- (3 left, by OmacVM's 3 horizontal); true for your "unset" of it: nothing left to do.
  local function give_way(new)
    local asked = way(new)
    for i = #omarchys, 1, -1 do
      local old = omarchys[i]
      if asked and old.way and old.unset.fingers == new.fingers and (old.unset.mods or "") == (new.mods or "") then
        if asked == old.way then   -- after this an "unset" of it means the new line
          table.remove(omarchys, i)
          if new.action == "unset" then return old.gone end
          if not old.gone then set(old.unset) end
        elseif new.action ~= "unset" and not old.gone and asked:find("[" .. old.way .. "]") then
          old.gone = true
          set(old.unset)
        end
      end
    end
  end

  local function see(g)
    if loading and g.action ~= "unset" then note(g) else return give_way(g) end
  end

  hl.gesture = function(g)
    local ok, done = pcall(see, g)
    if ok and done then return end
    -- Hyprland names the line that calls it in an error: a call that says it comes from
    -- the line that asked, not from here.
    local at = debug.getinfo(2, "Sl")
    local call = at and at.currentline > 0 and load(("\n"):rep(at.currentline - 1) .. "local set, g = ... set(g)", at.source)
    if call then call(set, g) else set(g) end
  end

  local done = require(GESTURES)   -- Hyprland's own: an error in Omarchy's file shows as it would without this
  loading = false
  omacvm_gestures = omarchys   -- for omacvm check: this ran
  return done
end
