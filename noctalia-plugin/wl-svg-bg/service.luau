-- Coordinates wl-svg-bg, an external WebKitGTK layer-shell renderer, with
-- noctalia: yields noctalia's Background surface on the outputs the renderer
-- owns, and drives the renderer's systemd user unit.
--
-- The renderer cannot live in here: it needs WebKit to run the SVG's CSS
-- animation live, which a sandboxed Luau plugin cannot host.

local UNIT = "wl-svg-bg.service"
local ENV_DIR = "~/.local/state/wl-svg-bg"
local ENV_FILE = ENV_DIR .. "/env"
local TITLE = "Animated SVG wallpaper"

-- Connectors we have told noctalia to yield, so onOutputsChanged only claims
-- what is new. noctalia's own managed set is runtime-only and clears on restart,
-- which is why the script body re-claims rather than relying on onEnable.
local owned = {}

-- `detached` runs without a result callback, for use during teardown: onExit
-- side effects are discarded, but runAsync spawns immediately.
local function systemctl(verb, detached)
    local command = "systemctl --user " .. verb .. " " .. UNIT
    if detached then
        noctalia.runAsync(command)
        return
    end
    if not noctalia.commandExists("systemctl") then
        noctalia.notifyError(TITLE, "systemctl not found; cannot manage " .. UNIT)
        return
    end
    noctalia.runAsync(command, function(result)
        if result.exitCode ~= 0 then
            noctalia.notifyError(TITLE, "systemctl " .. verb .. " failed ("
                .. tostring(result.exitCode) .. "): " .. tostring(result.stderr))
        end
    end)
end

-- Publish the chosen SVG where the unit's EnvironmentFile picks it up.
local function writeEnv(svg)
    noctalia.mkdirAll(ENV_DIR)
    local ok, err = noctalia.writeFile(ENV_FILE, "WL_SVG_BG_SVG=" .. svg .. "\n")
    if not ok then
        noctalia.notifyError(TITLE, "Cannot write " .. ENV_FILE .. ": " .. tostring(err))
    end
    return ok
end

local function claimOutputs()
    for _, output in ipairs(noctalia.outputs()) do
        if not owned[output.name] then
            noctalia.setWallpaperEnabled(output.name, false)
            owned[output.name] = true
        end
    end
end

local function releaseOutputs()
    for name in pairs(owned) do
        noctalia.setWallpaperEnabled(name, true)
    end
    owned = {}
end

-- `verb` is "start" where the renderer may already be running (noctalia launch,
-- explicit enable) and "restart" when the SVG changed. Clearing the SVG is the
-- supported off-switch: it releases the outputs and stops the renderer.
local function activate(verb)
    local svg = noctalia.getConfig("svg")
    if svg == nil or svg == "" then
        if next(owned) ~= nil then
            releaseOutputs()
            systemctl("stop")
        else
            noctalia.notifyError(TITLE, "No SVG selected. Choose one in the plugin settings.")
        end
        return
    end
    if not writeEnv(svg) then
        return
    end
    claimOutputs()
    systemctl(verb)
end

activate("start")

function onEnable()
    activate("start")
end

function onOutputsChanged()
    if next(owned) ~= nil then
        claimOutputs()
    end
end

function onConfigChanged()
    activate("restart")
end

function onExit(_, reason)
    -- "reload" is a script edit and "shutdown" is the session ending; the
    -- renderer should survive both.
    --
    -- Deliberately no releaseOutputs() here. setWallpaperEnabled queues a side
    -- effect, and the host's Stop path discards onExit's side effects entirely
    -- (script_runtime.cpp:527-537), so it would be dead code. Disabling the
    -- plugin therefore leaves the outputs yielded until noctalia restarts, which
    -- clears the runtime-only managed set. Clearing the SVG setting is the clean
    -- off-switch.
    if reason == "disable" or reason == "uninstall" then
        systemctl("stop", true)
    end
end
