-- Stub host + harness for service.luau. Run: lua noctalia-plugin/tests/test_service.lua
local SERVICE = "noctalia-plugin/wl-svg-bg/service.luau"

-- Loads service.luau against a fresh stub host. Returns the recorded call log.
local function load_service(svg, outputs)
    local calls = {}
    local function record(...) table.insert(calls, { ... }) end
    noctalia = {
        outputs = function() return outputs end,
        getConfig = function(key) if key == "svg" then return svg end end,
        commandExists = function() return true end,
        mkdirAll = function() return true end,
        expandPath = function(p) return p end,
        log = function() end,
        writeFile = function(path, data) record("writeFile", path, data) return true end,
        setWallpaperEnabled = function(name, on) record("setWallpaperEnabled", name, on) end,
        runAsync = function(cmd) record("runAsync", cmd) return true end,
        notifyError = function(title, body) record("notifyError", title, body) end,
    }
    onEnable, onOutputsChanged, onConfigChanged, onExit = nil, nil, nil, nil
    dofile(SERVICE)
    return calls
end

local function find(calls, kind, arg)
    for _, c in ipairs(calls) do
        if c[1] == kind and (arg == nil or c[2] == arg) then return c end
    end
end

local function count(calls, kind)
    local n = 0
    for _, c in ipairs(calls) do if c[1] == kind then n = n + 1 end end
    return n
end

local TWO = { { name = "DP-1" }, { name = "HDMI-A-1" } }

-- 1. Loading with an SVG configured writes the env file, claims every output,
--    and starts (not restarts) the unit.
local calls = load_service("/tmp/wall.svg", TWO)
assert(find(calls, "writeFile", "~/.local/state/wl-svg-bg/env"), "env file not written")
assert(find(calls, "writeFile")[3] == "WL_SVG_BG_SVG=/tmp/wall.svg\n", "env body wrong")
assert(find(calls, "setWallpaperEnabled", "DP-1")[3] == false, "DP-1 not claimed")
assert(find(calls, "setWallpaperEnabled", "HDMI-A-1")[3] == false, "HDMI-A-1 not claimed")
assert(find(calls, "runAsync")[2] == "systemctl --user start wl-svg-bg.service", "wrong start command")

-- 2. An output appearing later is claimed exactly once; already-owned ones are
--    not re-claimed.
calls = load_service("/tmp/wall.svg", TWO)
local before = count(calls, "setWallpaperEnabled")
table.insert(TWO, { name = "DP-3" })
onOutputsChanged()
assert(count(calls, "setWallpaperEnabled") == before + 1, "onOutputsChanged should claim only the new output")
assert(find(calls, "setWallpaperEnabled", "DP-3")[3] == false, "DP-3 not claimed")
table.remove(TWO)

-- 3. Clearing the SVG releases every output and stops the unit. This is the
--    supported runtime off-switch, because onConfigChanged side effects flush.
calls = load_service("/tmp/wall.svg", TWO)
noctalia.getConfig = function(key) if key == "svg" then return "" end end
onConfigChanged()
assert(find(calls, "setWallpaperEnabled", "DP-1")[3] == false, "sanity: initial claim")
local released = false
for _, c in ipairs(calls) do
    if c[1] == "setWallpaperEnabled" and c[2] == "DP-1" and c[3] == true then released = true end
end
assert(released, "DP-1 not released when the SVG was cleared")
assert(find(calls, "runAsync", "systemctl --user stop wl-svg-bg.service"), "unit not stopped")

-- 4. Changing the SVG restarts the unit with the new path.
calls = load_service("/tmp/a.svg", TWO)
noctalia.getConfig = function(key) if key == "svg" then return "/tmp/b.svg" end end
onConfigChanged()
assert(find(calls, "runAsync", "systemctl --user restart wl-svg-bg.service"), "unit not restarted")
local wrote_b = false
for _, c in ipairs(calls) do
    if c[1] == "writeFile" and c[3] == "WL_SVG_BG_SVG=/tmp/b.svg\n" then wrote_b = true end
end
assert(wrote_b, "new SVG not written to the env file")

-- 5. A script reload must not touch the renderer.
calls = load_service("/tmp/wall.svg", TWO)
local before_reload = count(calls, "runAsync")
onExit(0, "reload")
assert(count(calls, "runAsync") == before_reload, "reload must not stop the unit")

-- 6. Disable stops the unit and must NOT call setWallpaperEnabled: side effects
--    from onExit are discarded by the host, so such a call is dead code.
calls = load_service("/tmp/wall.svg", TWO)
local before_disable = count(calls, "setWallpaperEnabled")
onExit(0, "disable")
assert(find(calls, "runAsync", "systemctl --user stop wl-svg-bg.service"), "disable must stop the unit")
assert(count(calls, "setWallpaperEnabled") == before_disable,
       "onExit must not call setWallpaperEnabled: the host discards side effects during teardown")

-- 7. With no SVG configured, claim nothing and start nothing, so noctalia keeps
--    drawing its own wallpaper rather than leaving the outputs black.
calls = load_service("", TWO)
assert(count(calls, "setWallpaperEnabled") == 0, "must not claim outputs without an SVG")
assert(count(calls, "runAsync") == 0, "must not start the unit without an SVG")
assert(find(calls, "notifyError"), "must report the missing SVG")

print("service.luau: all tests passed")
