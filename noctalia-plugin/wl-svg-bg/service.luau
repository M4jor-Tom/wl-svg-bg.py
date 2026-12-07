-- The player owns sampling and rendering. This service owns output takeover
-- and a single systemd unit, whether declared by Home Manager or transient.
local BIN = "wl-svg-bg"
local UNIT = BIN .. ".service"
local ENV_DIR = "~/.local/state/wl-svg-bg"
local ENV_FILE = ENV_DIR .. "/env"
local TITLE = "Animated SVG wallpaper"
local owned = {}
local ready = false
local selected = nil
local generation = 0

local function claimOutputs()
    for _, output in ipairs(noctalia.outputs()) do
        if not owned[output.name] then
            noctalia.setWallpaperEnabled(output.name, false)
            owned[output.name] = true
        end
    end
end

local function releaseOutputs()
    ready = false
    for name in pairs(owned) do
        noctalia.setWallpaperEnabled(name, true)
    end
    owned = {}
end

-- The picker value is data for systemd's EnvironmentFile, not shell text.
local function writeEnv(path)
    if path:find("%c") then
        return nil, "Control characters are not supported in wallpaper paths"
    end
    local escaped = path:gsub('([\\"])', "\\%1")
    local body = 'WL_SVG_BG_INPUT="' .. escaped .. '"\n'
    local previous = noctalia.readFile(ENV_FILE)
    noctalia.mkdirAll(ENV_DIR)
    local ok, err = noctalia.writeFile(ENV_FILE, body)
    if not ok then
        return nil, "Cannot write " .. ENV_FILE .. ": " .. tostring(err)
    end
    return (previous and previous ~= "" and previous ~= body) and "restart" or "start"
end

local function failed(message)
    releaseOutputs()
    noctalia.notifyError(TITLE, message)
end

local function started()
    ready = true
    claimOutputs()
end

-- Ignore callbacks for a selection the user has since cleared or replaced.
local function run(ticket, command, callback)
    noctalia.runAsync(command, function(result)
        if ticket == generation then
            callback(result)
        end
    end)
end

local function startTransient(ticket)
    if not noctalia.commandExists(BIN) then
        failed(BIN .. " is not installed or not on PATH")
        return
    end
    local envFile = noctalia.expandPath(ENV_FILE):gsub("'", "'\\''")
    run(
        ticket,
        "systemd-run --user --collect --unit="
            .. UNIT
            .. " --service-type=notify -p Restart=on-failure -p RestartPreventExitStatus=2"
            .. " -p EnvironmentFile='"
            .. envFile
            .. "' "
            .. BIN,
        function(result)
            if result.exitCode == 0 then
                started()
            else
                failed("Could not start wallpaper: " .. tostring(result.stderr))
            end
        end
    )
end

local function activate()
    generation = generation + 1
    local ticket = generation
    local previous = selected
    selected = noctalia.getConfig("svg") -- retain existing saved selections
    if not selected or selected == "" then
        releaseOutputs()
        if previous and previous ~= "" then
            run(ticket, "systemctl --user stop " .. UNIT, function(result)
                if result.exitCode ~= 0 then
                    noctalia.notifyError(
                        TITLE,
                        "Could not stop wallpaper: " .. tostring(result.stderr)
                    )
                end
            end)
        else
            noctalia.notifyError(TITLE, "Choose a wallpaper file in the plugin settings")
        end
        return
    end
    local verb, err = writeEnv(selected)
    if not verb then
        -- The previous file is still in effect if publishing the new selection failed.
        noctalia.notifyError(TITLE, err)
        return
    end
    if not noctalia.commandExists("systemctl") then
        failed("systemctl not found; cannot manage " .. UNIT)
        return
    end
    if verb == "restart" then
        releaseOutputs()
    end
    run(ticket, "systemctl --user " .. verb .. " " .. UNIT, function(result)
        if result.exitCode == 0 then
            started()
            return
        end
        -- A malformed project fails before READY=1. Never replace a failed
        -- declared unit with a transient one; fall back only if it is absent.
        run(ticket, "systemctl --user show --property=LoadState --value " .. UNIT, function(state)
            if state.stdout and state.stdout:match("^%s*not%-found%s*$") then
                startTransient(ticket)
            else
                failed(
                    "Could not start wallpaper: "
                        .. tostring(result.stderr)
                        .. ". See journalctl --user -u "
                        .. UNIT
                )
            end
        end)
    end)
end

activate()

function onEnable()
    activate()
end

function onOutputsChanged()
    if ready then
        claimOutputs()
    end
end

function onConfigChanged()
    activate()
end

function onExit(_, reason)
    generation = generation + 1
    -- onExit wallpaper side effects are discarded. Clear the picker for
    -- explicit release; the unit survives a plugin reload or shell restart.
    if reason == "disable" or reason == "uninstall" then
        noctalia.runAsync("systemctl --user stop " .. UNIT)
    end
end
