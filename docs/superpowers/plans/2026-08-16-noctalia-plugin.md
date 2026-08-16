# wl-svg-bg as a noctalia plugin — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship `wl-svg-bg` as a noctalia plugin that makes noctalia yield its Background surface on the outputs the renderer owns, replacing interlock's global wallpaper disable.

**Architecture:** Three units. `wallpaper.py` keeps drawing SVG surfaces and stays completely unaware of noctalia. A new Luau `[[service]]` plugin calls `noctalia.setWallpaperEnabled(connector, false)` to claim outputs and drives a systemd user unit. A new `homeModules.default` exported by this flake declares that unit plus the plugin source, so consumers import one module instead of knowing the binary exists.

**Tech Stack:** Python 3 + PyGObject (GTK4, WebKitGTK 6, gtk4-layer-shell), Luau (noctalia `plugin_api = 17`), Nix flakes, home-manager, systemd user units.

**Spec:** `docs/superpowers/specs/2026-08-16-noctalia-plugin-design.md`

## Global Constraints

Every task's requirements implicitly include this section.

- **`wl-svg-bg` must stay usable standalone.** `nix run . -- --svg wall.svg` keeps working on sway / Hyprland / bare niri with noctalia absent. The plugin is additive: new directories and new flake outputs, nothing restructured.
- **The `LD_PRELOAD` fix in `flake.nix`'s `preFixup` must survive every change.** Without `LD_PRELOAD=…/libgtk4-layer-shell.so`, GTK falls back to a normal toplevel window. See `CLAUDE.md`.
- **`plugin_api = 17` exactly.** Below 17, `onEnable` and the `Disable`/`Uninstall` exit reasons do not fire (`plugin_manager.cpp:593,609`). noctalia 5.0.0's supported range is 3–21.
- **Plugin id is `theta/wl-svg-bg`.** The `[[service]]` entry id is `takeover`, so its IPC address is `theta/wl-svg-bg:takeover`.
- **Never call `noctalia.setWallpaperEnabled` or `noctalia.notifyError` from `onExit`.** Both queue side effects that the teardown path discards (`script_runtime.cpp:527-537`). Only `noctalia.runAsync` works there.
- **noctalia's `wallpaper.enabled` must stay `true`.** The takeover is a no-op without it (`wallpaper.cpp:951`).
- Systemd unit name: `wl-svg-bg.service`. Env file: `~/.local/state/wl-svg-bg/env`, containing `WL_SVG_BG_SVG=<path>`.
- The noctalia source tree referenced throughout is GC-ephemeral. Re-derive with:
  `nix eval --raw --impure --expr '(builtins.getFlake "git+file:///home/Interlock").inputs.noctalia.outPath'`

## File Structure

| Path | Responsibility | Task |
|---|---|---|
| `wallpaper.py` | draw one surface per connected output; resync on hotplug | 1 |
| `noctalia-plugin/wl-svg-bg/plugin.toml` | manifest: id, api version, service entry, `svg` setting | 2 |
| `noctalia-plugin/wl-svg-bg/translations/en.json` | labels for the `svg` setting (`label_key` is mandatory) | 2 |
| `noctalia-plugin/wl-svg-bg/service.luau` | claim/release outputs; drive the systemd unit | 3 |
| `noctalia-plugin/tests/test_service.lua` | stub-host unit tests for `service.luau` | 3 |
| `flake.nix` | adds `packages.noctalia-plugin`, `homeModules.{default,noctalia}`, `checks` | 2, 4 |
| `home-module.nix` | the systemd unit only — no noctalia references | 4 |
| `noctalia-module.nix` | imports the above, adds the noctalia plugin registration | 4 |
| `CLAUDE.md` | document the plugin half | 5 |
| `/home/Interlock/modules/pc/animated-wallpaper.nix` | collapse to import + enable | 6 |

---

### Task 1: Monitor hotplug in `wallpaper.py`

Independent of all noctalia work — this is a latent bug fix for the standalone
renderer, and it must land first because the plugin tells noctalia to yield
outputs that `wallpaper.py` would otherwise never draw.

**Files:**
- Modify: `wallpaper.py:32-68`

**Interfaces:**
- Consumes: nothing.
- Produces: `_plan(live: set[str], held: set[str]) -> tuple[set[str], set[str]]`, `_make_surface(app, monitor, svg_path) -> Gtk.ApplicationWindow`, and a new `--self-check` CLI flag. No task depends on these; they are internal.

- [ ] **Step 1: Write the failing self-check**

Add to `wallpaper.py`, immediately after the `_HTML` constant:

```python
def _plan(live, held):
    """Connectors to create surfaces for, and connectors whose surfaces to drop."""
    return live - held, held - live


def _self_check():
    assert _plan({"DP-1"}, set()) == ({"DP-1"}, set())
    assert _plan({"DP-1"}, {"DP-1"}) == (set(), set())
    assert _plan(set(), {"DP-1"}) == (set(), {"DP-1"})
    assert _plan({"DP-1", "HDMI-A-1"}, {"DP-1"}) == ({"HDMI-A-1"}, set())
    assert _plan({"HDMI-A-1"}, {"DP-1"}) == ({"HDMI-A-1"}, {"DP-1"})
    print("wl-svg-bg: self-check ok")
```

Then rewrite `main()` so the flag exists but `--svg` stays required for normal runs:

```python
def main():
    parser = argparse.ArgumentParser(description="Live animated-SVG wallpaper for niri.")
    parser.add_argument("--svg", help="Path to the animated SVG.")
    parser.add_argument("--self-check", action="store_true",
                        help="Run internal assertions and exit.")
    args = parser.parse_args()

    if args.self_check:
        _self_check()
        return

    if not args.svg:
        parser.error("--svg is required")

    svg_path = os.path.abspath(args.svg)
    if not os.path.isfile(svg_path):
        print(f"bgsvg-wallpaper: SVG not found: {svg_path}", file=sys.stderr)
        raise SystemExit(1)

    app = Gtk.Application(application_id="org.bgsvg.Wallpaper",
                          flags=Gio.ApplicationFlags.NON_UNIQUE)
    app.connect("activate", _on_activate, svg_path)
    app.run(None)
```

- [ ] **Step 2: Run it to verify the surface logic is not yet wired**

```sh
nix build && ./result/bin/wl-svg-bg --self-check
```

Expected: prints `wl-svg-bg: self-check ok`. This proves `_plan` is correct in
isolation. `_on_activate` still ignores it — that is Step 3.

If `nix build` fails here, stop: the `preFixup` `LD_PRELOAD` block or the
`substituteInPlace` shebang pin has been disturbed.

- [ ] **Step 3: Wire the resync into activate**

Replace `_make_surface`'s ending and all of `_on_activate`:

```python
def _make_surface(app, monitor, svg_path):
    win = Gtk.ApplicationWindow(application=app)
    LayerShell.init_for_window(win)
    LayerShell.set_monitor(win, monitor)
    LayerShell.set_layer(win, LayerShell.Layer.BACKGROUND)
    for edge in (LayerShell.Edge.LEFT, LayerShell.Edge.RIGHT,
                 LayerShell.Edge.TOP, LayerShell.Edge.BOTTOM):
        LayerShell.set_anchor(win, edge, True)
    LayerShell.set_exclusive_zone(win, -1)
    LayerShell.set_keyboard_mode(win, LayerShell.KeyboardMode.NONE)

    view = WebKit.WebView()
    view.get_settings().set_allow_file_access_from_file_urls(True)
    view.load_html(_HTML.format(svg=svg_path), "file:///")
    win.set_child(view)
    win.present()
    return win


def _sync_surfaces(app, monitors, svg_path, surfaces):
    live = {}
    for i in range(monitors.get_n_items()):
        monitor = monitors.get_item(i)
        # get_connector() is always set on Wayland; the fallback only keeps two
        # unnamed monitors from collapsing onto one dict key.
        live[monitor.get_connector() or f"<unnamed-{i}>"] = monitor

    add, drop = _plan(set(live), set(surfaces))
    for name in add:
        surfaces[name] = _make_surface(app, live[name], svg_path)
    for name in drop:
        surfaces.pop(name).destroy()


def _on_activate(app, svg_path):
    # GTK quits when the last window closes, which would kill us during a
    # transient zero-monitor state (all outputs asleep, or a lone monitor
    # unplugged). Hold the app so only an explicit exit ends it.
    app.hold()
    monitors = Gdk.Display.get_default().get_monitors()
    surfaces = {}
    monitors.connect("items-changed",
                     lambda *_: _sync_surfaces(app, monitors, svg_path, surfaces))
    _sync_surfaces(app, monitors, svg_path, surfaces)
```

- [ ] **Step 4: Verify both the self-check and a real run**

```sh
nix build && ./result/bin/wl-svg-bg --self-check
```
Expected: `wl-svg-bg: self-check ok`.

Then, inside a running wlr-layer-shell session:
```sh
./result/bin/wl-svg-bg --svg /path/to/wall.svg
```
Expected: the SVG animates as the background on every monitor. stderr must show
**no** `layer surface` / `not a layer` warnings. Confirm it is a background
surface, not a floating window.

- [ ] **Step 5: Verify hotplug**

With the renderer running, unplug and replug a monitor (or toggle one off/on in
the compositor). Expected: the surface disappears and reappears; the process does
not exit; no traceback on stderr.

If you have only one monitor, use `wlr-randr --output <name> --off` then `--on`,
or niri's `niri msg output <name> off` / `on`.

- [ ] **Step 6: Commit**

```bash
git add wallpaper.py
git commit -m "fix: create and drop wallpaper surfaces as monitors come and go

The monitor list was read once at activate, so a monitor plugged in later never
got a surface. Resync on the display's items-changed signal instead, keyed by
connector name, and hold the GApplication so a transient zero-monitor state does
not trip GTK's quit-on-last-window-close.

Adds --self-check, which asserts the add/drop planning and exits."
```

---

### Task 2: Plugin manifest, translations, and package output

Ships a loadable-but-inert plugin: noctalia discovers and validates it, and the
service entry does nothing yet. Splitting the manifest from the logic lets a
reviewer reject the Luau behaviour without rejecting the packaging.

**Files:**
- Create: `noctalia-plugin/wl-svg-bg/plugin.toml`
- Create: `noctalia-plugin/wl-svg-bg/translations/en.json`
- Create: `noctalia-plugin/wl-svg-bg/service.luau` (placeholder body, replaced in Task 3)
- Modify: `flake.nix:50-53` (the packages attrset)

**Interfaces:**
- Consumes: nothing.
- Produces: `packages.noctalia-plugin` — a derivation whose `$out` is a directory of plugin subdirectories, i.e. `$out/wl-svg-bg/plugin.toml` exists. Task 4 sets a noctalia `kind = "path"` source to this path. The declared setting key is `svg` (type `file`), read in Task 3 via `noctalia.getConfig("svg")`.

- [ ] **Step 1: Write the manifest**

Create `noctalia-plugin/wl-svg-bg/plugin.toml`:

```toml
id = "theta/wl-svg-bg"
name = "Animated SVG Wallpaper"
version = "0.1.0"
author = "theta"
license = "MIT"
description = "Renders a live CSS-animated SVG as the wallpaper via wl-svg-bg (WebKitGTK on a layer-shell surface), and yields noctalia's Background surface on the outputs it owns."
plugin_api = 17
tags = ["wallpaper"]

[[service]]
id = "takeover"
entry = "service.luau"

[[setting]]
key = "svg"
type = "file"
label_key = "settings.svg.label"
description_key = "settings.svg.description"
extensions = ["svg"]
default = ""
```

The setting is plugin-level, not `[[service.setting]]`: entry-level settings on a
service entry are a hard parse error (`plugin_manifest.cpp:378,410`).

- [ ] **Step 2: Write the translations**

Create `noctalia-plugin/wl-svg-bg/translations/en.json`. noctalia flattens nested
objects with `.`, so this yields the keys `settings.svg.label` and
`settings.svg.description` (`plugin_i18n.cpp:14-24`):

```json
{
  "settings": {
    "svg": {
      "label": "Animated SVG",
      "description": "Path to the CSS-animated SVG to render as the wallpaper. Clear this field to hand the wallpaper back to noctalia and stop the renderer."
    }
  }
}
```

- [ ] **Step 3: Write a placeholder service entry**

Create `noctalia-plugin/wl-svg-bg/service.luau`. A service source that reads
empty is rejected (`plugin_service_host.cpp:95`), so it needs real content:

```lua
-- Replaced in Task 3 with the output-takeover and unit-driving logic.
noctalia.log("wl-svg-bg: service loaded")
```

- [ ] **Step 4: Add the package output**

In `flake.nix`, inside the `let` block that defines `wl-svg-bg`, add:

```nix
          noctalia-plugin = pkgs.runCommand "wl-svg-bg-noctalia-plugin" { } ''
            mkdir -p $out
            cp -r ${./noctalia-plugin/wl-svg-bg} $out/wl-svg-bg
          '';
```

and change the returned attrset to:

```nix
        {
          inherit wl-svg-bg noctalia-plugin;
          default = wl-svg-bg;
        }
```

- [ ] **Step 5: Verify the built layout and manifest**

```sh
nix build .#noctalia-plugin
test -f result/wl-svg-bg/plugin.toml && echo "layout ok"
test -f result/wl-svg-bg/service.luau && echo "entry ok"
test -f result/wl-svg-bg/translations/en.json && echo "i18n ok"
nix shell nixpkgs#yq-go -c yq -p toml '.id, .plugin_api, .service[0].entry' result/wl-svg-bg/plugin.toml
```

Expected: three `ok` lines, then `theta/wl-svg-bg`, `17`, `service.luau`.

The nesting matters: noctalia scans a source root's *subdirectories* for
`plugin.toml` (`plugin_registry.cpp:60-74`), so `$out/plugin.toml` would not be
found — it must be `$out/wl-svg-bg/plugin.toml`.

- [ ] **Step 6: Confirm the default package is untouched**

```sh
nix build && ./result/bin/wl-svg-bg --self-check
```
Expected: `wl-svg-bg: self-check ok`. This guards the standalone constraint.

- [ ] **Step 7: Commit**

```bash
git add noctalia-plugin flake.nix
git commit -m "feat: add the noctalia plugin manifest and package output

Declares theta/wl-svg-bg as a plugin_api 17 service entry with a plugin-level
file setting for the SVG. packages.noctalia-plugin builds the directory layout a
noctalia kind=path source scans. The service body is a placeholder."
```

---

### Task 3: The `service.luau` takeover logic

**Files:**
- Modify: `noctalia-plugin/wl-svg-bg/service.luau` (replaces the Task 2 placeholder)
- Create: `noctalia-plugin/tests/test_service.lua`

**Interfaces:**
- Consumes: `packages.noctalia-plugin` layout and the `svg` setting key from Task 2.
- Produces: the global callbacks noctalia invokes — `onEnable()`, `onOutputsChanged()`, `onConfigChanged()`, `onExit(signal, reason)`. Deliberately **no** `update()` global, so `hasGlobal("update")` stays false and the service never ticks (`script_runtime.cpp:765`). Task 4 depends only on the unit name `wl-svg-bg.service` and the env path `~/.local/state/wl-svg-bg/env`.

- [ ] **Step 1: Write the failing test**

Create `noctalia-plugin/tests/test_service.lua`. It stubs the host API, loads the
real `service.luau`, and records every host call. It runs under plain Lua 5.1 —
the service uses only Lua-5.1-compatible syntax, and Luau has no `loadstring`.

> **The stub below is the version this plan originally shipped and it has a hole
> — see the shipped file for the corrected one.** Its `runAsync` takes only
> `cmd`, so the result callback is dropped and never invoked, and every non-zero
> `exitCode` path in `service.luau` goes untested. That is how "a failed start
> leaves the outputs yielded forever" survived review. The stub must call `cb`
> with a controllable exit code, and must give `readFile` back what `writeFile`
> wrote so the start-vs-restart comparison is exercised too.

```lua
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
```

- [ ] **Step 2: Run it to verify it fails**

```sh
nix shell nixpkgs#lua5_1 -c lua noctalia-plugin/tests/test_service.lua
```

Expected: FAIL on the first assertion (`env file not written`) — the Task 2
placeholder only calls `noctalia.log`.

- [ ] **Step 3: Write the implementation**

Replace `noctalia-plugin/wl-svg-bg/service.luau` entirely:

> **Superseded by the shipped file — read that, not this.** Review found three
> defects in the version below, all fixed in
> `noctalia-plugin/wl-svg-bg/service.luau`: `onOutputsChanged` gated on `owned`
> instead of on the `svg` setting (a load with every output asleep disarmed it
> for the session); a failed `start` left the outputs yielded with nothing
> drawing on them; and `activate` chose `start`/`restart` from its caller instead
> of from whether the env file's content actually changed, so a declarative SVG
> change did nothing until the next relogin.

```lua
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
```

- [ ] **Step 4: Run the tests to verify they pass**

```sh
nix shell nixpkgs#lua5_1 -c lua noctalia-plugin/tests/test_service.lua
```

Expected: `service.luau: all tests passed`.

Note test 6 asserts an *absence* — that `onExit` does not call
`setWallpaperEnabled`. If a future reader "fixes" that omission, this test fails
and points them at the reason.

- [ ] **Step 5: Rebuild the plugin package**

```sh
nix build .#noctalia-plugin && grep -q "setWallpaperEnabled" result/wl-svg-bg/service.luau && echo "packaged ok"
```
Expected: `packaged ok`.

- [ ] **Step 6: Commit**

```bash
git add noctalia-plugin
git commit -m "feat: claim and release noctalia outputs from the plugin service

The service claims every output on load and on onOutputsChanged, writes the
chosen SVG to the unit's env file, and drives systemctl. Clearing the SVG setting
releases the outputs and stops the renderer; that is the runtime off-switch,
because onConfigChanged side effects flush and onExit's do not.

Tests stub the host API and load the real service under Lua 5.1."
```

---

### Task 4: `homeModules.default` and `homeModules.noctalia`

Owns everything about *launching* the renderer, so consumers never name the
binary. Split into two modules — Step 2 documents the evaluation failure that
forces the split.

**Files:**
- Create: `home-module.nix`, `noctalia-module.nix`
- Modify: `flake.nix` (add `homeModules` and `checks` outputs)

**Interfaces:**
- Consumes: `packages.wl-svg-bg` (Task 1), `packages.noctalia-plugin` (Task 2), and the unit name / env path contract from Task 3.
- Produces: `homeModules.default` declaring `programs.wl-svg-bg.{enable, svg, package, pluginManagesLifecycle}`, and `homeModules.noctalia` which imports it and adds the plugin registration. Task 6 picks exactly one of the two.

- [ ] **Step 1: Write the unit module**

Create `home-module.nix`. It knows nothing about noctalia — that separation is
what avoids an infinite recursion; Step 2 explains why.

```nix
# home-manager module: runs wl-svg-bg as a systemd user service.
# noctalia integration lives in noctalia-module.nix, deliberately separate.
{ self }:
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.wl-svg-bg;
in
{
  # Guard against being imported into a NixOS module set, where
  # systemd.user.services.<name>.Service is a different shape entirely.
  _class = "homeManager";

  options.programs.wl-svg-bg = {
    enable = lib.mkEnableOption "the wl-svg-bg animated SVG wallpaper";

    svg = lib.mkOption {
      type = lib.types.path;
      description = ''
        The CSS-animated SVG to render. Used as the unit's fallback; when the
        noctalia plugin is active its settings picker overrides this at runtime.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.wl-svg-bg;
      defaultText = lib.literalExpression "wl-svg-bg.packages.\${system}.wl-svg-bg";
      description = "The wl-svg-bg package to run.";
    };

    pluginManagesLifecycle = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Keep the unit out of the session's wanted-by set because something else
        starts and stops it. Set to true by noctalia-module.nix, where the plugin
        owns the lifecycle; starting it from both would race noctalia's own
        Background surface at boot.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.user.services.wl-svg-bg = {
      Unit = {
        Description = "Animated SVG wallpaper (WebKitGTK on a layer-shell surface)";
        PartOf = [ config.wayland.systemd.target ];
        After = [ config.wayland.systemd.target ];
      };

      Service = {
        # WL_SVG_BG_SVG comes from Environment= below, overridden by the
        # EnvironmentFile the noctalia plugin writes when the user picks an SVG.
        # Verified on this system: EnvironmentFile does win over Environment.
        ExecStart = "${cfg.package}/bin/wl-svg-bg --svg \${WL_SVG_BG_SVG}";
        Environment = [ "WL_SVG_BG_SVG=${cfg.svg}" ];
        EnvironmentFile = "-%h/.local/state/wl-svg-bg/env";
        Restart = "on-failure";
      };
    }
    # optionalAttrs is safe here: it shapes `systemd.*`, a different top-level
    # attribute from the `programs.*` that holds the option being read, so there
    # is no fixed-point cycle. Contrast Step 2.
    // lib.optionalAttrs (!cfg.pluginManagesLifecycle) {
      Install.WantedBy = [ config.wayland.systemd.target ];
    };
  };
}
```

- [ ] **Step 2: Write the noctalia module**

Create `noctalia-module.nix`:

```nix
# home-manager module: registers the wl-svg-bg noctalia plugin, so noctalia
# yields its Background surface on the outputs the renderer owns.
#
# Import this INSTEAD of home-module.nix (it imports that itself), and only in a
# configuration where noctalia's own home-manager module is imported — it writes
# programs.noctalia.settings, which has to be a declared option.
{ self }:
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.wl-svg-bg;
  plugin = self.packages.${pkgs.stdenv.hostPlatform.system}.noctalia-plugin;
in
{
  _class = "homeManager";

  imports = [ (import ./home-module.nix { inherit self; }) ];

  config = {
    # Unconditional on purpose: importing this module IS the statement that the
    # plugin owns the lifecycle. Keeping the definition unconditional also keeps
    # this module's contribution to `programs.*` a fixed shape, which is what
    # avoids the recursion described below.
    programs.wl-svg-bg.pluginManagesLifecycle = true;

    programs.noctalia.settings.plugins = lib.mkIf cfg.enable {
      # `source`, SINGULAR — it is a TOML array-of-tables key, read as
      # `(*pluginsTbl)["source"]` at config_validate.cpp:739. The C++ struct
      # field is named `sources`, which is NOT the config key: writing `sources`
      # here validates with only a warning and is then ignored, so the plugin
      # never loads and nothing starts the unit. Do not "correct" this to plural.
      #
      # Declaring any source drops noctalia's built-in defaults
      # (config_validate.cpp:741), so re-assert them alongside ours.
      source = [
        { kind = "git"; name = "official"; location = "https://github.com/noctalia-dev/official-plugins"; }
        { kind = "git"; name = "community"; location = "https://github.com/noctalia-dev/community-plugins"; }
        { kind = "path"; name = "wl-svg-bg"; location = "${plugin}"; }
      ];
      enabled = [ "theta/wl-svg-bg" ];
    };
  };
}
```

**Why two modules instead of one conditional.** A single module that shapes
`programs.noctalia.*` from a boolean living at `programs.wl-svg-bg.*` cannot
work. This was established by evaluation, not guessed — both horns fail:

- `lib.optionalAttrs cond` decides whether the `programs` key exists *at all* in
  the returned attrset. The module system must force `cond` to learn that shape,
  but `cond` is itself part of `config.programs` — the very value being computed.
  Infinite recursion, for **any** value of the boolean, not merely an
  auto-detected default.
- `lib.mkIf cond` keeps the key structurally present and so fixes the recursion,
  but it registers a definition against `programs.noctalia` even when the
  condition is `false`, producing `The option 'programs.noctalia' does not exist`
  for anyone who does not have noctalia.

Splitting removes the conditional entirely: you import the module whose behaviour
you want. Do not re-merge these two modules.

- [ ] **Step 3: Wire the outputs and checks into `flake.nix`**

Add to the flake's returned attrset, alongside `packages`:

```nix
      homeModules = {
        default = import ./home-module.nix { inherit self; };
        noctalia = import ./noctalia-module.nix { inherit self; };
      };

      checks = forAll (pkgs: {
        # The unit module alone, with noctalia nowhere in sight.
        home-module =
          let
            evaluated = pkgs.lib.evalModules {
              modules = [
                { options.systemd = pkgs.lib.mkOption { type = pkgs.lib.types.attrs; default = { }; }; }
                {
                  options.wayland.systemd.target =
                    pkgs.lib.mkOption { type = pkgs.lib.types.str; default = "graphical-session.target"; };
                }
                (import ./home-module.nix { inherit self; })
                { programs.wl-svg-bg = { enable = true; svg = "/tmp/wall.svg"; }; }
              ];
              # `lib` is passed explicitly: plain `lib.evalModules` does not
              # inject it the way NixOS's own evalModules call does.
              specialArgs = {
                inherit pkgs;
                lib = pkgs.lib;
              };
            };
            unit = evaluated.config.systemd.user.services.wl-svg-bg;
          in
          pkgs.runCommand "check-home-module"
            {
              execStart = unit.Service.ExecStart;
              install = builtins.toJSON (unit.Install or { });
              # These two are a cross-component contract with the already-shipped
              # noctalia-plugin/wl-svg-bg/service.luau, which writes
              # ~/.local/state/wl-svg-bg/env containing WL_SVG_BG_SVG=<path>.
              # Nothing else guards them, and a silent drift here means the
              # settings picker appears to work while changing nothing.
              envFile = unit.Service.EnvironmentFile;
              environment = builtins.toJSON unit.Service.Environment;
            }
            ''
              echo "ExecStart=$execStart"
              echo "Install=$install"
              echo "EnvironmentFile=$envFile"
              echo "Environment=$environment"
              case "$execStart" in
                *--svg*) ;;
                *) echo "ExecStart is missing --svg"; exit 1 ;;
              esac
              # Inside a Nix '' '' string, ''${...} escapes the interpolation so
              # the literal reaches the shell; a bare ${...} would be read as a
              # Nix variable and fail to parse.
              case "$execStart" in
                *"\''${WL_SVG_BG_SVG}"*) ;;
                *) echo "ExecStart must expand \''${WL_SVG_BG_SVG}"; exit 1 ;;
              esac
              [ "$envFile" = "-%h/.local/state/wl-svg-bg/env" ] || {
                echo "EnvironmentFile must match the path service.luau writes"; exit 1; }
              case "$environment" in
                *WL_SVG_BG_SVG=*) ;;
                *) echo "Environment must seed WL_SVG_BG_SVG as the fallback"; exit 1 ;;
              esac
              case "$install" in
                *WantedBy*graphical-session.target*) ;;
                *) echo "Install.WantedBy must be present without the noctalia module"; exit 1 ;;
              esac
              touch $out
            '';

        # The noctalia module: registers the plugin AND suppresses Install.
        # This is the path that previously hit infinite recursion, so this check
        # exists specifically so that regression cannot return silently.
        noctalia-module =
          let
            evaluated = pkgs.lib.evalModules {
              modules = [
                { options.systemd = pkgs.lib.mkOption { type = pkgs.lib.types.attrs; default = { }; }; }
                {
                  options.wayland.systemd.target =
                    pkgs.lib.mkOption { type = pkgs.lib.types.str; default = "graphical-session.target"; };
                }
                # Stands in for noctalia's own home-manager module.
                # attrsOf anything, NOT plain attrs: `types.attrs`'s merge does
                # not discharge a nested mkIf, so `plugins.enabled` comes back
                # missing and the check fails for the wrong reason.
                {
                  options.programs.noctalia = pkgs.lib.mkOption {
                    type = pkgs.lib.types.attrsOf pkgs.lib.types.anything;
                    default = { };
                  };
                }
                (import ./noctalia-module.nix { inherit self; })
                { programs.wl-svg-bg = { enable = true; svg = "/tmp/wall.svg"; }; }
              ];
              specialArgs = {
                inherit pkgs;
                lib = pkgs.lib;
              };
            };
            plugins = evaluated.config.programs.noctalia.settings.plugins;
            unit = evaluated.config.systemd.user.services.wl-svg-bg;
          in
          pkgs.runCommand "check-noctalia-module"
            {
              enabled = builtins.toJSON plugins.enabled;
              # Serialise the WHOLE source list, not just names: `location` is the
              # only reason a kind="path" source exists, and mapping to names left
              # it unevaluated so the plugin derivation was never even built.
              source = builtins.toJSON plugins.source;
              install = builtins.toJSON (unit.Install or { });
              # A positive assertion, so this check cannot pass merely because
              # `unit` was malformed and `Install or {}` fell through to default.
              execStart = unit.Service.ExecStart;
            }
            ''
              echo "enabled=$enabled"
              echo "source=$source"
              echo "install=$install"
              case "$enabled" in
                *theta/wl-svg-bg*) ;;
                *) echo "plugin id not enabled"; exit 1 ;;
              esac
              for want in official community wl-svg-bg; do
                case "$source" in
                  *"\"$want\""*) ;;
                  *) echo "plugin source '$want' missing"; exit 1 ;;
                esac
              done
              case "$source" in
                *wl-svg-bg-noctalia-plugin*) ;;
                *) echo "path source location does not point at the plugin derivation"; exit 1 ;;
              esac
              case "$install" in
                *WantedBy*) echo "Install.WantedBy must be absent when the plugin owns the lifecycle"; exit 1 ;;
                *) ;;
              esac
              case "$execStart" in
                *--svg*) ;;
                *) echo "unit is malformed: ExecStart missing --svg"; exit 1 ;;
              esac
              touch $out
            '';
      });
```

- [ ] **Step 3b: Run the checks**

```sh
nix flake check
```

Expected: both checks pass. `noctalia-module` is the regression guard for the
recursion described in Step 2 — if it ever reports `infinite recursion`, a
conditional has crept back into a single module.

- [ ] **Step 4: Verify `EnvironmentFile` actually overrides `Environment`**

This is the one systemd behaviour the design assumes and the check cannot prove.

```sh
mkdir -p ~/.local/state/wl-svg-bg
printf 'WL_SVG_BG_SVG=/tmp/override.svg\n' > ~/.local/state/wl-svg-bg/env
systemd-run --user --wait --pipe \
  --property="Environment=WL_SVG_BG_SVG=/tmp/fallback.svg" \
  --property="EnvironmentFile=-%h/.local/state/wl-svg-bg/env" \
  /bin/sh -c 'echo $WL_SVG_BG_SVG'
```

Expected: `/tmp/override.svg`.

**Settled: it printed `/tmp/override.svg` — `EnvironmentFile` wins.** The
fallback (drop `Environment`, pre-seed the state file) was not needed. The
consequence is that the unit's declarative `Environment=` is shadowed for good
once the plugin has written the file, which is why `service.luau` compares the
file's content and issues `restart` rather than `start` when it differs.

- [ ] **Step 5: Confirm nothing regressed**

```sh
nix build && ./result/bin/wl-svg-bg --self-check
nix build .#noctalia-plugin && test -f result/wl-svg-bg/plugin.toml && echo "plugin ok"
```
Expected: `wl-svg-bg: self-check ok`, then `plugin ok`.

- [ ] **Step 6: Commit**

```bash
git add home-module.nix noctalia-module.nix flake.nix
git commit -m "feat: export a home-manager module that owns the launch mechanism

Declares the wl-svg-bg user unit and, when noctalia is present, registers the
plugin as a kind=path source. Consumers import this instead of knowing the binary
exists, and the unit and plugin stay version-locked to one flake.

Re-asserts noctalia's official and community plugin sources, because declaring
any source drops the built-in defaults."
```

---

### Task 5: Document the plugin half in `CLAUDE.md`

**Files:**
- Modify: `CLAUDE.md`

**Interfaces:**
- Consumes: everything from Tasks 1–4.
- Produces: nothing consumed by later tasks.

- [ ] **Step 1: Extend the Commands section**

Add under the existing fenced command block:

```sh
nix build .#noctalia-plugin --no-link     # the noctalia plugin directory
nix flake check                           # evaluates both home-manager modules
nix build && ./result/bin/wl-svg-bg --self-check
nix shell nixpkgs#lua5_1 -c lua noctalia-plugin/tests/test_service.lua
```

`--no-link` on the plugin build matters: without it, `nix build .#noctalia-plugin`
repoints `./result` at the plugin directory, which has no `bin/`, and the
`--self-check` line below then fails with a confusing "No such file".

- [ ] **Step 1b: Correct two now-stale pre-existing sentences**

Tasks 1-4 made these misleading. Both are in `CLAUDE.md`'s existing prose, not in
anything this task adds.

Replace `wallpaper.py is the whole program; flake.nix packages it.` with:

```markdown
`wallpaper.py` is the renderer and the only part that draws; `flake.nix` packages
it alongside the noctalia plugin (`packages.noctalia-plugin`) and the two
home-manager modules described below.
```

Then, in the paragraph beginning `Must run **inside a running wlr-layer-shell
Wayland session**`, replace its first sentence with:

```markdown
The renderer must run **inside a running wlr-layer-shell Wayland session** (niri,
sway, Hyprland, …); the build, `nix flake check`, `--self-check` and the Lua test
above all run anywhere.
```

- [ ] **Step 2: Add an Architecture subsection**

Append to the Architecture section:

```markdown
**The noctalia plugin.** `noctalia-plugin/wl-svg-bg/` is a Luau `[[service]]`
plugin (`plugin_api = 17`) that calls `noctalia.setWallpaperEnabled(connector,
false)` so noctalia tears down its own Background surface on the outputs this
renderer owns, and drives the `wl-svg-bg.service` user unit that
`homeModules.default` declares. The renderer itself stays noctalia-agnostic —
`wallpaper.py` never learns noctalia exists, and `--svg` keeps working standalone.

**Two home-manager modules, deliberately.** `homeModules.default` declares only
the unit. `homeModules.noctalia` imports it and adds the plugin registration.
They are split because one module cannot conditionally shape
`programs.noctalia.*` from a boolean living at `programs.wl-svg-bg.*`:
`optionalAttrs` must force the condition to know whether the `programs` key
exists, but that condition is part of the value being computed — infinite
recursion for any value — while `mkIf` registers a definition against
`programs.noctalia` even when false, erroring for anyone without noctalia.
**Do not re-merge them.**

**Four traps worth not rediscovering.**
1. noctalia's externally-managed set is runtime-only and clears on restart, so
   the service re-claims from its script body rather than from `onEnable` (which
   fires only on explicit enable).
2. Side effects issued from `onExit` are silently discarded by the host, so
   `setWallpaperEnabled` cannot release outputs there — clearing the plugin's
   `svg` setting is the supported off-switch.
3. The plugin-source config key is **`plugins.source`, singular**
   (`config_validate.cpp:739`). `sources` is the C++ struct field name, not the
   TOML key; writing it validates with only a warning and is then ignored, so
   nothing loads and nothing starts.
4. Declaring any source drops noctalia's built-in `official`/`community`
   defaults, so `noctalia-module.nix` re-asserts them.

See the spec for the source references.
```

- [ ] **Step 3: Verify the documented commands actually run**

Run each command from Step 1 in order. Expected: all succeed. Fix the doc if any
command name drifted during Tasks 1–4.

- [ ] **Step 4: Commit**

```bash
git add CLAUDE.md
git commit -m "docs: describe the noctalia plugin half and its two gotchas"
```

---

### Task 6: Collapse interlock's `animated-wallpaper.nix`

**This task edits a different repository (`/home/Interlock`). Confirm with the
user before running it.** Everything before this point is self-contained in
`wl-svg-bg`.

**Files:**
- Modify: `/home/Interlock/modules/pc/animated-wallpaper.nix`
- Check: `/home/Interlock/flake.nix` (the `wl-svg-bg` input must exist; it already does)

**Interfaces:**
- Consumes: `homeModules.default` and its `programs.wl-svg-bg.{enable, svg}` options from Task 4.
- Produces: nothing.

- [ ] **Step 0: Branch in the interlock repo**

`/home/Interlock` is a **separate git repository**, currently checked out on
`feature/openkj` — one commit of unrelated work ahead of `main`. Do not commit
onto it. Branch from `main` so this change is independent:

```sh
cd /home/Interlock
git status --short          # expect clean
git checkout -b feature/wl-svg-bg-plugin main
```

If the tree is not clean, stop and report `BLOCKED` — do not stash or discard
someone else's work.

- [ ] **Step 1: Record the current plugin list**

```sh
rg -n "plugins" -A 10 /home/Interlock/modules/pc/noctalia.nix
```

Write down the exact `plugins.enabled` list. At the time of writing it is
`noctalia/translator`, `alexander/game-launcher`, `noctalia/screen_recorder`,
`nightwatch75/file-search`. Step 5 checks these survive.

- [ ] **Step 2: Rewrite the module**

Replace the whole of `/home/Interlock/modules/pc/animated-wallpaper.nix`:

```nix
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.animatedWallpaper;
in
{
  options.animatedWallpaper = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Render a live CSS-animated SVG as the niri wallpaper (WebKitGTK layer-shell). When noctalia is enabled, its plugin makes noctalia yield the outputs this renders on.";
    };
    svgDir = lib.mkOption {
      type = lib.types.path;
      example = lib.literalExpression "./wallpaper";
      description = "Directory containing `wall.svg` — the CSS-animated SVG to display.";
    };
  };

  config = lib.mkIf cfg.enable {
    home-manager.users."${config.username}" = {
      # Two modules, not one conditional: the noctalia variant writes
      # programs.noctalia.settings, which only exists when noctalia's own
      # home-manager module is imported — which interlock does exactly when
      # config.noctalia.enable is true.
      imports = [
        (
          if config.noctalia.enable then
            inputs.wl-svg-bg.homeModules.noctalia
          else
            inputs.wl-svg-bg.homeModules.default
        )
      ];

      programs.wl-svg-bg = {
        enable = true;
        svg = "${cfg.svgDir}/wall.svg";
      };
    };
  };
}
```

Removed deliberately:
- `niri.settings.spawn-at-startup` — the systemd unit replaces it.
- `noctalia.settings.wallpaper.enabled = lib.mkForce false` — the takeover is a
  no-op unless `wallpaper.enabled` is `true` (`wallpaper.cpp:951`), so this line
  would silently disable the whole mechanism.
- `home.packages = [ pkg ]` — the unit references the binary by store path. Add
  it back only if you want `wl-svg-bg` on your interactive `PATH`.

- [ ] **Step 3: Lint the interlock flake**

```sh
cd /home/Interlock && nix flake check
```
Expected: passes.

Note `/home/Interlock` is a **shared modules flake**, not a system config — it
exports `nixosModules` only (see its `AGENTS.md`). Do **not** look for
`nixosConfigurations` here; they live in `/etc/nixos`, which consumes interlock
via `git+file:///home/Interlock`. Step 4 evaluates there.

- [ ] **Step 4: Evaluate the host config with the local flake overridden in**

interlock's `wl-svg-bg` input is `github:M4jor-Tom/wl-svg-bg.py`, so it will not
see `homeModules.default` until this branch is published. Override it to the
local checkout to evaluate now:

```sh
cd /etc/nixos
nix eval --raw \
  --override-input interlock /home/Interlock \
  --override-input interlock/wl-svg-bg /home/theta/repos/wl-svg-bg \
  ".#nixosConfigurations.Tau.config.home-manager.users.theta.systemd.user.services.wl-svg-bg.Service.ExecStart"
```

**Two overrides, both needed.** `/etc/nixos` pins interlock by revision in its
`flake.lock`, so without the first override you evaluate the *old* interlock
without your edit. The second points interlock's own `wl-svg-bg` input (normally
`github:M4jor-Tom/wl-svg-bg.py`) at this working tree. If the nested override
form does not resolve, report the exact error and the invocation that did work —
do not silently drop an override and call the check passed.
Expected: a store path ending in `/bin/wl-svg-bg --svg ${WL_SVG_BG_SVG}`.

This is an evaluation-only check. **Do not run `nixos-rebuild switch`** — that
needs sudo and a relogin, and is left to the user (see Step 7).

- [ ] **Step 5: Verify the plugin list survived the source declaration**

This is the trap from the spec: cross-module merging of
`programs.noctalia.settings.plugins.enabled` may concatenate or last-win.

```sh
cd /etc/nixos
nix eval --json \
  --override-input interlock /home/Interlock \
  --override-input interlock/wl-svg-bg /home/theta/repos/wl-svg-bg \
  ".#nixosConfigurations.Tau.config.home-manager.users.theta.programs.noctalia.settings.plugins"
```

Note the key to inspect is `source` (singular), not `sources`.

Expected: `enabled` holds all four pre-existing ids (`noctalia/translator`,
`alexander/game-launcher`, `noctalia/screen_recorder`, `nightwatch75/file-search`)
**plus** `theta/wl-svg-bg`; `source` holds three entries (`official`,
`community`, `wl-svg-bg`).

**Settled: it concatenates.** Measured on the Tau config — `enabled` came back
with all five ids and `source` with all three. The last-wins fallback (add
`"theta/wl-svg-bg"` to `/home/Interlock/modules/pc/noctalia.nix` and stop the
module declaring it a second time) is not needed. This closes trap 2 in the spec.

- [ ] **Step 6: Confirm interlock no longer names the renderer**

```sh
rg -n "wallpaper\.py|bin/wl-svg-bg|theta/wl-svg-bg|spawn-at-startup|mkForce" \
  /home/Interlock/modules/pc/animated-wallpaper.nix
```
Expected: **no matches**.

- [ ] **Step 7: Commit in the interlock repo**

Note `docs/roadmap/planned/noctalia_plugin.md` and `CLAUDE.md` are untracked in
`wl-svg-bg`; leave them alone here, Step 8 handles the roadmap doc.

```bash
cd /home/Interlock
git add modules/pc/animated-wallpaper.nix
git commit -m "refactor(animated-wallpaper): import wl-svg-bg's home module

Drops the niri spawn-at-startup entry and the global noctalia wallpaper disable.
The renderer now runs as a user unit declared by wl-svg-bg's own home module, and
its noctalia plugin makes noctalia yield only the outputs it draws on, so the
wallpaper UI stays coherent instead of being globally force-disabled.

The mkForce false had to go regardless: noctalia ignores the external-managed
takeover entirely while wallpaper.enabled is false."
```

- [ ] **Step 8: Move the roadmap doc**

Back in `wl-svg-bg`:

`docs/roadmap/` is **untracked**, so `git mv` would fail. Use a plain move:

```bash
mkdir -p docs/roadmap/done
mv docs/roadmap/planned/noctalia_plugin.md docs/roadmap/done/noctalia_plugin.md
```

Add this note at the top of that file, under the `**Status:**` line:

```markdown
> **Superseded.** All four open questions are resolved in
> `docs/superpowers/specs/2026-08-16-noctalia-plugin-design.md`, which is the
> authoritative design. Two claims below are wrong and kept only for history:
> `plugin_api = 3` (17 is required), and the assumption that plugins cannot
> supervise a process (`runStream` can — it was rejected on trade-offs, not
> capability).
```

```bash
git add docs/roadmap
git commit -m "docs: mark the noctalia plugin roadmap item done"
```

- [ ] **Step 9: Hand the live verification to the user**

Everything above is evaluation-only. These need sudo, a relogin, and physical
monitor hotplug, so they are **not** run by the implementer — collect them in the
report for the user:

**Both repos have to land together.** interlock's `wl-svg-bg` input is
`github:M4jor-Tom/wl-svg-bg.py` and its own change lives on the unmerged branch
`feature/wl-svg-bg-plugin`, while `/etc/nixos` pins interlock **by revision**. So
until this branch is published *and* interlock's `flake.lock` is updated *and*
`/etc/nixos` re-locks interlock, a plain `nixos-rebuild` deploys the old
`animated-wallpaper.nix` — the one with `spawn-at-startup` and
`wallpaper.enabled = mkForce false`. It will look like it succeeded.

1. Deploy. Until both repos are published, **two** overrides are needed, exactly
   as in Steps 4 and 5 — one override is not enough and fails silently:

   ```sh
   sudo nixos-rebuild switch --flake /etc/nixos \
     --override-input interlock /home/Interlock \
     --override-input interlock/wl-svg-bg /home/theta/repos/wl-svg-bg
   ```

   Then relogin. Afterwards, confirm the new module is what got deployed:
   `rg -n "spawn-at-startup|mkForce" /home/Interlock/modules/pc/animated-wallpaper.nix`
   → no matches.
2. `systemctl --user status wl-svg-bg` → active, one process.
3. The SVG animates on every monitor.
4. `journalctl --user -u noctalia | rg "managed by external source"` → one line
   per owned connector.
5. `journalctl --user -u wl-svg-bg | rg -i "layer surface|not a layer"` → **no
   matches**. Any match means the `LD_PRELOAD` fix regressed.
6. Hotplug a monitor → a surface appears on it and noctalia yields it.
7. Change the SVG in noctalia Settings → the wallpaper reloads.
8. Clear the SVG setting → outputs released, noctalia's wallpaper returns, unit
   stops. Then `systemctl --user restart noctalia` → it stays off (the plugin
   re-reads an empty `svg` and claims nothing). Note the next rebuild re-seeds
   `plugin_settings."theta/wl-svg-bg".svg` and turns it back on; clearing the
   setting is a runtime off-switch, not a permanent one.
9. The pre-existing noctalia plugins still load.
10. `systemctl --user restart noctalia` with the SVG unchanged → the wallpaper
    does **not** reload. This is the property systemd was chosen for over
    `runStream`; if it fails, that decision was wrong and the spec needs
    revisiting.
11. **The declarative path.** Change `svgDir` in
    `/home/Interlock/modules/pc/animated-wallpaper.nix` (or whatever feeds it) to
    a different animated SVG, rebuild as in item 1 — **no relogin** — and the
    wallpaper changes. This is the other half of item 10: home-manager restarts
    noctalia and the renderer in unspecified order, and `EnvironmentFile`
    permanently shadows the unit's `Environment=`, so this only works because the
    plugin compares the env file's content and issues `restart` instead of
    `start` when it differs. If the wallpaper only changes after a relogin, that
    comparison broke.

**Rollback.** If the screen comes up bare (no wallpaper at all),
`systemctl --user restart noctalia` will **not** help — the plugin re-claims the
outputs on every load. The two escapes are: clear the `svg` setting in noctalia
Settings (releases the outputs and stops the unit immediately), or
`sudo nixos-rebuild --rollback switch`.

---

## Self-Review

**Spec coverage:**

| Spec section | Task |
|---|---|
| Phase 1, monitor hotplug | 1 |
| Phase 2, `plugin.toml` + translations + `packages.noctalia-plugin` | 2 |
| Phase 2, `service.luau` hooks and `onExit` constraint | 3 |
| Phase 3, `homeModules.default` and the unit | 4 |
| Trap 1, plugin-source defaults | 4 Step 1 (re-asserted), 6 Step 4 (verified) |
| Trap 2, list merge semantics | 6 Step 4, with the documented fallback |
| Phase 4, interlock collapse | 6 |
| Error handling (notifyError, commandExists, writeFile failure) | 3 Step 3 |
| Verification items 1–10 | 6 Step 5 |

**Known gaps, deliberate:** the `runStream` rejection and the upstream `onExit`
side-effect bug are recorded in the spec but produce no task — the first is a
decision, the second is an upstream report the user opted not to file as part of
this work.

**Type consistency:** `_plan(live, held) -> (add, drop)` is used consistently in
Tasks 1. The setting key `svg` is identical across `plugin.toml` (Task 2),
`noctalia.getConfig("svg")` (Task 3) and the tests. The unit name
`wl-svg-bg.service` and env path `~/.local/state/wl-svg-bg/env` match across
Tasks 3, 4 and 6. Option names `programs.wl-svg-bg.{enable, svg, package,
pluginManagesLifecycle}` are declared in Task 4 and consumed identically in
Task 6. (The `noctalia` bool this plan originally named was abandoned as
unimplementable — it forced its own fixed point — and replaced by
`pluginManagesLifecycle` plus the two modules `homeModules.{default,noctalia}`.)
