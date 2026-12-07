-- Stub host + harness for service.luau. Run: lua noctalia-plugin/tests/test_service.lua
local SERVICE = "noctalia-plugin/wl-svg-bg/service.luau"
local ENV = "~/.local/state/wl-svg-bg/env"

-- Stub state, reset per load: `files` is the filesystem readFile/writeFile share,
-- `exit_code` is what the stubbed runAsync reports back to service.luau.
local files, exit_code, missing, no_unit

-- Loads service.luau against a fresh stub host. Returns the recorded call log.
-- opts.exitCode seeds the command results; opts.env pre-seeds the env file, as
-- a previous run (or a previous SVG) would have left it; opts.missing names a
-- command that is not installed; opts.no_unit fails only `systemctl`, which is
-- what an install with no declarative unit looks like.
local function load_service(svg, outputs, opts)
    opts = opts or {}
    files = opts.env and { [ENV] = opts.env } or {}
    exit_code = opts.exitCode or 0
    missing = opts.missing
    no_unit = opts.no_unit

    local calls = {}
    local function record(...)
        table.insert(calls, { ... })
    end
    noctalia = {
        outputs = function()
            return outputs
        end,
        getConfig = function(key)
            if key == "svg" then
                return svg
            end
        end,
        commandExists = function(cmd)
            return cmd ~= missing
        end,
        mkdirAll = function()
            return true
        end,
        expandPath = function(p)
            return p
        end,
        log = function() end,
        readFile = function(path)
            return files[path]
        end,
        writeFile = function(path, data)
            record("writeFile", path, data)
            files[path] = data
            return true
        end,
        setWallpaperEnabled = function(name, on)
            record("setWallpaperEnabled", name, on)
        end,
        -- The callback is what service.luau's failure handling hangs off; a stub
        -- that drops it hides every non-zero exit path.
        runAsync = function(cmd, cb)
            record("runAsync", cmd)
            if opts.defer and cb then
                table.insert(opts.defer, cb)
                return true
            end
            if cb and cmd:find(" show ", 1, true) then
                cb({ exitCode = 0, stdout = no_unit and "not-found\n" or "loaded\n" })
                return true
            end
            local code = (no_unit and cmd:find("^systemctl") and 1) or exit_code
            if cb then
                cb({ exitCode = code, stdout = "", stderr = "stub", timedOut = false })
            end
            return true
        end,
        notifyError = function(title, body)
            record("notifyError", title, body)
        end,
    }
    onEnable, onOutputsChanged, onConfigChanged, onExit = nil, nil, nil, nil
    dofile(SERVICE)
    return calls
end

local function find(calls, kind, arg)
    for _, c in ipairs(calls) do
        if c[1] == kind and (arg == nil or c[2] == arg) then
            return c
        end
    end
end

local function count(calls, kind)
    local n = 0
    for _, c in ipairs(calls) do
        if c[1] == kind then
            n = n + 1
        end
    end
    return n
end

-- Counts setWallpaperEnabled(_, on) calls: `on == false` is a claim, `true` a release.
local function wallpaper(calls, on)
    local n = 0
    for _, c in ipairs(calls) do
        if c[1] == "setWallpaperEnabled" and c[3] == on then
            n = n + 1
        end
    end
    return n
end

local TWO = { { name = "DP-1" }, { name = "HDMI-A-1" } }

-- 1. Loading with an SVG configured writes the env file, claims every output,
--    and starts (not restarts) the unit.
local calls = load_service("/tmp/wall.svg", TWO)
assert(find(calls, "writeFile", ENV), "env file not written")
assert(find(calls, "writeFile")[3] == 'WL_SVG_BG_INPUT="/tmp/wall.svg"\n', "env body wrong")
assert(find(calls, "setWallpaperEnabled", "DP-1")[3] == false, "DP-1 not claimed")
assert(find(calls, "setWallpaperEnabled", "HDMI-A-1")[3] == false, "HDMI-A-1 not claimed")
assert(
    find(calls, "runAsync")[2] == "systemctl --user start wl-svg-bg.service",
    "wrong start command"
)

-- 2. An output appearing later is claimed exactly once; already-owned ones are
--    not re-claimed.
calls = load_service("/tmp/wall.svg", TWO)
local before = count(calls, "setWallpaperEnabled")
table.insert(TWO, { name = "DP-3" })
onOutputsChanged()
assert(
    count(calls, "setWallpaperEnabled") == before + 1,
    "onOutputsChanged should claim only the new output"
)
assert(find(calls, "setWallpaperEnabled", "DP-3")[3] == false, "DP-3 not claimed")
table.remove(TWO)

-- 3. Clearing the SVG releases every output and stops the unit. This is the
--    supported runtime off-switch, because onConfigChanged side effects flush.
calls = load_service("/tmp/wall.svg", TWO)
noctalia.getConfig = function(key)
    if key == "svg" then
        return ""
    end
end
onConfigChanged()
assert(find(calls, "setWallpaperEnabled", "DP-1")[3] == false, "sanity: initial claim")
local released = false
for _, c in ipairs(calls) do
    if c[1] == "setWallpaperEnabled" and c[2] == "DP-1" and c[3] == true then
        released = true
    end
end
assert(released, "DP-1 not released when the SVG was cleared")
assert(find(calls, "runAsync", "systemctl --user stop wl-svg-bg.service"), "unit not stopped")

-- 4. Changing the SVG restarts the unit with the new path.
calls = load_service("/tmp/a.svg", TWO)
noctalia.getConfig = function(key)
    if key == "svg" then
        return "/tmp/b.svg"
    end
end
onConfigChanged()
assert(find(calls, "runAsync", "systemctl --user restart wl-svg-bg.service"), "unit not restarted")
local wrote_b = false
for _, c in ipairs(calls) do
    if c[1] == "writeFile" and c[3] == 'WL_SVG_BG_INPUT="/tmp/b.svg"\n' then
        wrote_b = true
    end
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
assert(
    find(calls, "runAsync", "systemctl --user stop wl-svg-bg.service"),
    "disable must stop the unit"
)
assert(
    count(calls, "setWallpaperEnabled") == before_disable,
    "onExit must not call setWallpaperEnabled: the host discards side effects during teardown"
)

-- 7. With no SVG configured, claim nothing and start nothing, so noctalia keeps
--    drawing its own wallpaper rather than leaving the outputs black.
calls = load_service("", TWO)
assert(count(calls, "setWallpaperEnabled") == 0, "must not claim outputs without an SVG")
assert(count(calls, "runAsync") == 0, "must not start the unit without an SVG")
assert(find(calls, "notifyError"), "must report the missing SVG")

-- 8. A start that fails hands the outputs back, so noctalia redraws its own
--    wallpaper instead of leaving a bare compositor background. The outputs are
--    claimed before systemctl runs, so without this they stay yielded forever.
calls = load_service("/tmp/wall.svg", TWO, { exitCode = 1 })
assert(wallpaper(calls, false) == 0, "a failed start must not claim any output")
onOutputsChanged()
assert(wallpaper(calls, false) == 0, "hotplug must not take over after a failed start")
assert(find(calls, "notifyError"), "a failed start must still notify")

-- 9. A start that succeeds keeps them.
calls = load_service("/tmp/wall.svg", TWO)
assert(wallpaper(calls, true) == 0, "a successful start must not release anything")
assert(count(calls, "notifyError") == 0, "a successful start must not notify")

-- 10. A failed `stop` is not a reason to re-claim: the SVG is gone, so the
--     outputs stay noctalia's even though systemctl reported failure.
calls = load_service("/tmp/wall.svg", TWO)
exit_code = 1
noctalia.getConfig = function(key)
    if key == "svg" then
        return ""
    end
end
onConfigChanged()
local after_stop = wallpaper(calls, false)
onOutputsChanged()
assert(wallpaper(calls, false) == after_stop, "a failed stop must not re-claim the outputs")

-- 11. I1: the env file already names a different SVG at load — a rebuild changed
--     it declaratively and restarted noctalia. EnvironmentFile shadows the unit's
--     Environment=, and a `start` on an already-running unit is a no-op, so this
--     must restart or the change waits for a relogin.
calls = load_service("/tmp/new.svg", TWO, { env = "WL_SVG_BG_SVG=/tmp/old.svg\n" })
assert(
    find(calls, "runAsync", "systemctl --user restart wl-svg-bg.service"),
    "a changed env file must restart the unit"
)

-- 12. I1, other half: identical content must NOT restart. This is what keeps a
--     plain noctalia restart from reloading the wallpaper (verification item 10).
calls = load_service("/tmp/wall.svg", TWO, { env = 'WL_SVG_BG_INPUT="/tmp/wall.svg"\n' })
assert(
    find(calls, "runAsync", "systemctl --user start wl-svg-bg.service"),
    "an unchanged env file must start, not restart"
)
assert(
    not find(calls, "runAsync", "systemctl --user restart wl-svg-bg.service"),
    "an unchanged env file must not restart the unit"
)

-- 13. I3: loading while every output is asleep (lid shut, or noctalia mid-restart)
--     claims nothing but still starts. When the outputs come back, onOutputsChanged
--     must claim them — gating that hook on the owned set would disarm it for the
--     session and leave both surfaces drawing.
local LATE = {}
calls = load_service("/tmp/wall.svg", LATE)
assert(count(calls, "setWallpaperEnabled") == 0, "nothing to claim with no outputs")
assert(find(calls, "runAsync", "systemctl --user start wl-svg-bg.service"), "unit must still start")
LATE[1] = { name = "DP-1" }
onOutputsChanged()
assert(
    find(calls, "setWallpaperEnabled", "DP-1"),
    "an output appearing after an empty load must be claimed"
)
assert(find(calls, "setWallpaperEnabled", "DP-1")[3] == false, "DP-1 claimed with the wrong value")

-- 14. No declarative unit — every install that is not home-manager's. `systemctl
--     start` fails because nothing wrote wl-svg-bg.service, so the renderer must
--     come up as a transient unit instead of the plugin giving up. The outputs
--     stay claimed and the user is not notified: this is the healthy Arch path,
--     not an error.
local TRANSIENT = "systemd-run --user --collect --unit=wl-svg-bg.service"
    .. " --service-type=notify -p Restart=on-failure -p RestartPreventExitStatus=2"
    .. " -p EnvironmentFile="
    .. "'"
    .. ENV
    .. "' wl-svg-bg"
calls = load_service("/tmp/wall.svg", TWO, { no_unit = true })
assert(
    find(calls, "runAsync", "systemctl --user start wl-svg-bg.service"),
    "the declarative unit must still be tried first"
)
assert(find(calls, "runAsync", TRANSIENT), "must fall back to a transient unit")
assert(wallpaper(calls, true) == 0, "a working fallback must not release the outputs")
assert(count(calls, "notifyError") == 0, "a working fallback must not notify")

-- 15. The SVG path must never ride on the command line: it travels in
--     EnvironmentFile, so a wallpaper under "~/My Wallpapers/" cannot be split.
for _, c in ipairs(calls) do
    assert(
        not (c[1] == "runAsync" and c[2]:find("/tmp/wall.svg", 1, true)),
        "no spawned command may embed the SVG path: " .. c[2]
    )
end

-- 16. Renderer genuinely absent: notify once, hand the outputs back, and do not
--     spawn a transient unit for a binary that is not there.
calls = load_service("/tmp/wall.svg", TWO, { no_unit = true, missing = "wl-svg-bg" })
assert(not find(calls, "runAsync", TRANSIENT), "must not spawn a missing binary")
assert(wallpaper(calls, false) == 0, "a missing renderer must not claim outputs")
assert(find(calls, "notifyError"), "a missing renderer must be reported")

-- A project and an SVG share both launch paths. File names never enter shell commands.
for _, transient in ipairs({ false, true }) do
    local path = '/tmp/My \\"wall".json'
    calls = load_service(path, TWO, { no_unit = transient })
    assert(
        find(calls, "writeFile")[3] == 'WL_SVG_BG_INPUT="/tmp/My \\\\\\"wall\\".json"\n',
        "systemd path escaping changed"
    )
    assert(wallpaper(calls, false) == 2, "valid project should claim both outputs")
    assert(not transient or find(calls, "runAsync", TRANSIENT), "missing transient launch")
    for _, c in ipairs(calls) do
        assert(
            c[1] ~= "runAsync" or not c[2]:find(path, 1, true),
            "picker path entered shell command"
        )
    end
end

-- A bad replacement hands already-owned outputs back; a failed declared unit is not missing.
calls = load_service("/tmp/good.svg", TWO)
exit_code = 1
noctalia.getConfig = function()
    return "/tmp/bad.json"
end
onConfigChanged()
assert(
    wallpaper(calls, true) == 2 and not find(calls, "runAsync", TRANSIENT),
    "bad project must restore native wallpaper without replacing the declared unit"
)
onOutputsChanged()
assert(wallpaper(calls, false) == 2, "failed replacement reclaimed a monitor")
calls = load_service("/tmp/bad.json", TWO, { no_unit = true, exitCode = 1 })
assert(
    find(calls, "runAsync", TRANSIENT) and find(calls, "notifyError"),
    "failed transient start must notify"
)
assert(wallpaper(calls, false) == 0, "bad transient project claimed a monitor")

-- Clearing while startup is pending stops it even if no output has yet been claimed.
local delayed = {}
calls = load_service("/tmp/active.json", TWO, { defer = delayed })
onOutputsChanged()
assert(wallpaper(calls, false) == 0, "startup has not signalled readiness")
noctalia.getConfig = function()
    return ""
end
onConfigChanged()
delayed[1]({ exitCode = 0 })
assert(
    find(calls, "runAsync", "systemctl --user stop wl-svg-bg.service"),
    "pending start must be stopped on clear"
)
assert(wallpaper(calls, false) == 0, "stale start claimed an output after clear")

print("service.luau: all tests passed")
