# Design: `wl-svg-bg` as a noctalia plugin

**Date:** 2026-08-16
**Status:** approved design, ready for an implementation plan
**Supersedes the open questions in:** `docs/roadmap/planned/noctalia_plugin.md`

## Goal

Integrate `wl-svg-bg` with the noctalia shell through noctalia's built-in
external-wallpaper takeover, packaged as a noctalia plugin. This replaces
interlock's current global `wallpaper.enabled = mkForce false`, which causes a
two-surface conflict and leaves noctalia's wallpaper UI inert.

## Decisions taken as settled

These were resolved in the roadmap doc and re-confirmed against source. Do not
re-litigate them.

- **Plugin — yes. Core PR embedding WebKit — no.** noctalia's wallpaper renderer
  is a lean C++/GL image compositor (`WallpaperSourceKind` is `Image | Color`
  only). `setOutputExternallyManaged` exists precisely so external renderers stay
  out of core.
- `wl-svg-bg` stays an external WebKit + `gtk4-layer-shell` process. WebKit is
  required to run the SVG's CSS animation live.
- The plugin is a thin coordination shim, not a renderer rewrite.

## Hard constraints

1. **`wl-svg-bg` stays usable standalone.** `wallpaper.py`'s interface and the
   `--svg` flag do not change. `nix run . -- --svg wall.svg` keeps working on
   sway / Hyprland / bare niri with noctalia absent. The plugin is *additive*:
   a new directory and a new flake output, nothing restructured.
2. **The `LD_PRELOAD` fix must survive.** `flake.nix`'s `preFixup` injects
   `LD_PRELOAD=…/libgtk4-layer-shell.so`; without it GTK falls back to a normal
   toplevel window. See `CLAUDE.md`.
3. `wl-svg-bg` stays renderer-agnostic about *which* SVG. Not coupled to
   `svg_builder`.

## Verified noctalia facts

Source: `github:noctalia-dev/noctalia` @ `eaa207e…` (v5.0.0), the rev pinned by
interlock. Re-derive the tree with:

```sh
nix eval --raw --impure --expr \
  '(builtins.getFlake "git+file:///home/Interlock").inputs.noctalia.outPath'
```

### The takeover mechanism

`noctalia.setWallpaperEnabled(connector, enabled)` in Luau routes to
`Wallpaper::setOutputExternallyManaged(connector, !enabled)`
(`src/app/application_services.cpp:567-570`). So `setWallpaperEnabled(conn, false)`
**is** the takeover. `wallpaper.cpp:906,936` then logs
`skipping {output} — managed by external source` and removes that output's
instance.

Two properties that shape the design:

- **It is a no-op unless `wallpaper.enabled` is true.** `setOutputExternallyManaged`
  only calls `syncInstances()` when `m_wallpaperEnabled` (`wallpaper.cpp:951`).
  This is why interlock's global `mkForce false` must be dropped, not kept.
- **It is runtime-only and cleared on restart** — by design, "re-asserted by the
  owner". So the plugin must claim outputs from its script body, not only from
  `onEnable`.

### Luau API surface actually available

Registered flat under `noctalia.*` (`src/scripting/luau_host.cpp:1585-1640`):

| Binding | Shape |
|---|---|
| `noctalia.outputs()` | array of `{name, description, width, height, x, y, scale, focused}`; `name` is the Wayland connector |
| `noctalia.setWallpaperEnabled(connector, enabled)` | the takeover |
| `noctalia.runAsync(cmd)` | detached spawn, `/bin/sh -lc`, double-fork + setsid |
| `noctalia.runAsync(cmd, cb)` | `cb` gets `{exitCode, stdout, stderr, timedOut, stdoutTruncated, stderrTruncated}` |
| `noctalia.commandExists(name)` | bool |
| `noctalia.getConfig(key)` | reads a manifest-declared setting; warns loudly on undeclared keys |
| `noctalia.writeFile(path, data)` / `mkdirAll(path)` | `(ok, err)`; **unsandboxed** — `luau_host.cpp:820` states "No sandbox — the trust model allows any path" |
| `noctalia.expandPath`, `notifyError`, `log` | as named |

`runAsync` gives no PID and no kill API — this is why lifecycle is delegated to
systemd rather than managed in Luau.

### Service entry lifecycle

`[[service]]` is a headless singleton runtime, started at launch and reachable by
IPC as `noctalia msg plugin theta/wl-svg-bg:takeover all <event>`
(`src/scripting/plugin_service_host.h`). Callbacks:

| Callback | When |
|---|---|
| script body | at noctalia launch, and on hot reload of the `.luau` file |
| `update()` | on a timer, **only if the global is defined** (`script_runtime.cpp:765`) |
| `onEnable()` | on *explicit* enable only — never at startup |
| `onOutputsChanged()` | on output set/geometry change; comment: "so a service can reconcile (e.g. relaunch a per-output child)" |
| `onConfigChanged()` | on settings change; reconfigures in place with no VM teardown |
| `onExit(signal, reason)` | `reason` ∈ `reload` \| `disable` \| `uninstall` \| `shutdown` |

**`plugin_api = 17` is required** (`kServiceLifecyclePluginApiVersion`). It gates
`onEnable` *and* the `Disable`/`Uninstall` exit reasons
(`plugin_manager.cpp:593,609`). Below 17 a disable arrives as `reason == "reload"`,
so the release/stop path would silently never fire. Current API is 21, oldest
supported is 3 — the roadmap doc's `plugin_api = 3` is stale and wrong for us.
`onOutputsChanged` itself is ungated.

Entry-level `[[service.setting]]` is **rejected at parse time**
(`plugin_manifest.cpp:378`, `entryKindSupportsSettings`; enforced at `:410`):
services are singletons
with no settings surface. Settings must be plugin-level `[[setting]]`.
`label_key` is mandatory and must resolve against `translations/<lang>.json`
(`plugin_manifest.cpp:353`).

### Distribution

`plugins.sources` accepts `kind = "path"`, whose root is scanned **in place** and
never written to (`plugin_catalog.cpp:257`, `plugin_file_cache.cpp:80`,
`plugin_source_paths.cpp:63`) — a read-only Nix store path works directly. The
registry iterates subdirectories looking for `plugin.toml` and reads the id from
the manifest, so the directory name is convention, not a constraint
(`plugin_registry.cpp:60`). A plugin is only loaded if its id is in
`plugins.enabled` (the registry's `m_enabledFilter`).

`theta/wl-svg-bg` is a valid id: each `/`-separated segment must start
alphanumeric and contain only alphanumerics, `_`, `-`, `.` (`plugin_id.h:10`).

## Architecture

Three units with one purpose each.

| Unit | Owns | Depends on |
|---|---|---|
| `wallpaper.py` | drawing SVG surfaces, one per connected output | GTK / WebKit / layer-shell only — **no noctalia awareness** |
| `noctalia-plugin/wl-svg-bg/` (new) | telling noctalia to yield outputs; driving the systemd unit | noctalia Luau API, `systemctl` |
| interlock `animated-wallpaper.nix` (rework) | the systemd user unit; declaring the plugin source and enabling it | both |

The renderer never learns noctalia exists; the plugin never draws. That boundary
is what keeps constraint 1 satisfiable.

Data flow when the user picks an SVG in noctalia Settings:

```
noctalia Settings (file picker, from [[setting]] type="file")
  -> onConfigChanged() in service.luau
  -> noctalia.writeFile("~/.local/state/wl-svg-bg/env", "WL_SVG_BG_SVG=<path>")
  -> systemctl --user restart wl-svg-bg.service
  -> unit reads EnvironmentFile, ExecStart=… --svg ${WL_SVG_BG_SVG}
```

## Phase 1 — monitor hotplug in `wallpaper.py`

Lands **first and on its own**, independent of any noctalia work.

`wallpaper.py:51` reads the monitor list once at activate. A monitor plugged in
later never gets a surface. This is a latent bug standalone, and a correctness
requirement under the plugin: `onOutputsChanged` would tell noctalia to yield an
output nobody draws, leaving it black.

Replace the one-shot loop with a resync keyed by connector name, connected to
`items-changed` on `Gdk.Display.get_default().get_monitors()`:

```python
live = {m.get_connector(): m for m in monitors}
for name in live.keys()    - surfaces.keys(): surfaces[name] = _make_surface(...)
for name in surfaces.keys() - live.keys():    surfaces.pop(name).destroy()
```

Plus `app.hold()`, so a transient zero-monitor state does not quit the process
via GTK's last-window-close. `_make_surface` gains a `return win`.

No CLI change, no new dependency. Standalone users on sway/Hyprland get the fix
too.

**Check:** a `--self-check` flag asserting the resync set-diff, since that is the
one piece of real logic in the file. It runs the asserts and exits before
touching GTK.

## Phase 2 — the plugin

```
noctalia-plugin/wl-svg-bg/
  plugin.toml
  service.luau
  translations/en.json
```

New flake output `packages.noctalia-plugin`: a `runCommand` copying that tree so
`$out/wl-svg-bg/plugin.toml` exists — exactly the layout a `kind = "path"` source
expects. `packages.default` stays `wl-svg-bg`.

### `plugin.toml`

- `id = "theta/wl-svg-bg"`, `name`, `version`, `author`, `license`, `description`
- `plugin_api = 17`
- one `[[service]]` entry, `id = "takeover"`, `entry = "service.luau"`
- one plugin-level `[[setting]]`: `key = "svg"`, `type = "file"`,
  `extensions = ["svg"]`, `label_key`, `description_key`

Plugin-level rather than entry-level because `[[service.setting]]` is a hard
parse error. noctalia renders the file picker on the plugin's settings page for
free — no `[[panel]]` entry needed.

### `service.luau`

Roughly 50 lines. Module state: `owned`, a set of claimed connector names.

| Hook | Action |
|---|---|
| script body | write env file → claim outputs → `systemctl --user start` |
| `onEnable()` | same as script body |
| `onOutputsChanged()` | claim any connector not already in `owned` |
| `onConfigChanged()` | rewrite env file → `systemctl --user restart` |
| `onExit(sig, reason)` | on `disable` / `uninstall` **only**: release outputs, `systemctl --user stop` |

Design points:

- **The script body claims, not just `onEnable`.** The managed set is runtime-only
  and `onEnable` fires only on explicit enable, so a noctalia restart would
  otherwise leave the outputs unclaimed.
- **`start` in the body, `restart` only in `onConfigChanged`.** `start` is a no-op
  when the unit is already running, so a noctalia restart does not flash the
  wallpaper by tearing down WebKit needlessly.
- **`reason == "reload"` and `"shutdown"` are ignored.** Editing the `.luau` file
  must not restart the renderer; on session shutdown the session tears the unit
  down anyway.
- **No `update()` global is defined**, so `hasGlobal("update")` is false and the
  service never ticks. Nothing here needs polling.
- Stale entries in `owned` after an unplug are harmless — the managed set is keyed
  by connector name, and re-plugging the same connector should stay claimed.

The env file path `~/.local/state/wl-svg-bg/env` is a stable literal on both
sides. `pluginDataDir()` was rejected because the unit would have to hardcode
noctalia's internal state layout anyway.

## Phase 3 — interlock rework

In `/home/Interlock/modules/pc/animated-wallpaper.nix`, keeping the existing
`animatedWallpaper.enable` / `svgDir` options and the opt-in/default-off
convention:

- **Remove** `niri.settings.spawn-at-startup`.
- **Remove** `noctalia.settings.wallpaper.enabled = mkForce false` — the takeover
  is inert without `wallpaper.enabled = true`.
- **Add** `systemd.user.services.wl-svg-bg`:
  - `ExecStart = "${pkg}/bin/wl-svg-bg --svg \${WL_SVG_BG_SVG}"`
  - `Environment = "WL_SVG_BG_SVG=${cfg.svgDir}/wall.svg"` as the fallback when
    the plugin has never written a choice
  - `EnvironmentFile = "-%h/.local/state/wl-svg-bg/env"` to override it
  - `PartOf` / `After` the wayland session target
  - `Install.WantedBy` **only when noctalia is disabled**. With noctalia enabled
    the plugin is the single lifecycle owner, so there is no boot-time
    two-surface overlap at all.
- **Add** the plugin source and enable it:
  `plugins.sources += [{ kind = "path"; name = "wl-svg-bg"; location = "${pluginPkg}"; }]`
  and `plugins.enabled += [ "theta/wl-svg-bg" ]`.

### Two integration traps

1. **Declaring any `[[plugins.source]]` drops the built-in defaults.**
   `config_validate.cpp:741` seeds `official` + `community` only
   `if (!sourcesConfigured && pc.sources.empty())`. Interlock must re-declare both
   explicitly alongside the path source, or it silently loses
   `noctalia/translator`, `alexander/game-launcher`, `noctalia/screen_recorder`
   and `nightwatch75/file-search`.
2. **List merge semantics across modules are unverified.**
   `programs.noctalia.settings` is `oneOf [tomlFormat.type str path]`. Cross-module
   attrset merging demonstrably works — the current `mkForce false` in
   `animated-wallpaper.nix` relies on it — but whether `plugins.enabled`
   *concatenates* or *last-wins* when set from both `noctalia.nix` and
   `animated-wallpaper.nix` decides whether those four plugins survive. Verify
   with `nix eval` on the built config before relying on it; fall back to setting
   both lists from a single module if it last-wins.

## Error handling

- `runAsync(cmd, cb)` is used for every `systemctl` call; a non-zero `exitCode`
  or `timedOut` surfaces through `noctalia.notifyError`.
- Empty or missing `svg` setting → notify and **claim nothing**, so noctalia keeps
  drawing its own wallpaper. Failing to a static wallpaper beats failing to black.
- `commandExists("systemctl")` guard before the first call.
- A `writeFile` failure aborts the start path rather than restarting the unit
  against a stale env file.

## Verification

There is no test suite (GUI + layer-shell), so verification is the manual run
documented in `CLAUDE.md`, extended. On host Tau (niri), after rebuild + relogin:

1. `--self-check` passes (Phase 1 logic).
2. Exactly one `wl-svg-bg` process; the SVG animates on every monitor.
3. noctalia's log shows `skipping <connector> — managed by external source` for
   each owned output.
4. stderr shows **no** `layer surface` / `not a layer` warnings — the `LD_PRELOAD`
   fix survived.
5. Hotplug a monitor: a surface appears on it, and noctalia yields it.
6. Change the SVG in noctalia Settings → the wallpaper reloads.
7. Disable the plugin → noctalia's own wallpaper returns on those outputs and the
   unit stops.
8. The four pre-existing noctalia plugins still load (trap 1).

## Out of scope

- Per-output SVG selection. One SVG on all outputs; `wl-svg-bg` already draws all
  monitors from one process. Add a per-connector setting only if asked.
- A `[[panel]]` entry. The plugin-level `[[setting]]` gives the file picker for
  free.
- `onIpc` handling. A CLI escape hatch is ~3 lines but nothing needs it yet.
- Making the unit name configurable.
- Upstreaming to the noctalia community plugin repo. Worth doing once this is
  proven on Tau; noted in the roadmap doc, not in this design.
