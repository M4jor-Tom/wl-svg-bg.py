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

`runAsync` gives no PID and no kill API.

### `runStream` supervision — considered and rejected

`noctalia.runStream(cmd, cb)` **does** give plugin-scoped process supervision, and
the rejection below is a trade-off call, not a capability gap. Do not re-litigate
it without new information.

`luau_host.h:101-104`: *"Cancellable: every active stream's process is terminated
when the host is destroyed (reload / runtime stop), so editing the script or
removing the widget kills the subprocess instead of leaking it."* Traced and
confirmed to be a real kill: `stopAllStreams()` (`luau_host.cpp:2186`) sets a
cancel flag → `process.cpp:458` → `terminateAndWait(pid, …)`, polled every 250 ms.

Rejected for two reasons:

1. **VM teardown includes every noctalia restart.** noctalia's own home-module
   sets `X-Restart-Triggers` on `config.toml` (`nix/home-module.nix:98-102`), so
   *every* NixOS config rebuild restarts noctalia. Under `runStream` that kills
   and respawns WebKit — a visible wallpaper reload on every rebuild. Under
   systemd the renderer is untouched.
2. **`runStream` children are not detached.** A hard noctalia kill orphans the
   renderer, and the next start spawns a second one on top of it.

Hence lifecycle is delegated to a systemd user unit.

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
| `homeModules.default` (new, this repo) | the systemd user unit; declaring the plugin source and enabling it | both |
| interlock `animated-wallpaper.nix` (rework) | choosing the SVG; turning it on | only the module above |

The renderer never learns noctalia exists; the plugin never draws. That boundary
is what keeps constraint 1 satisfiable.

**Why the unit references `wallpaper.py` at all, and why that is not interlock's
business.** A sandboxed Luau plugin cannot contain WebKit, and noctalia's plugin
system distributes Luau scripts and assets — not binaries with GTK/WebKit runtime
closures. So *something* must `exec` the renderer; that dependency is
unavoidable. What is avoidable is interlock knowing about it. The launch
mechanism therefore lives in a home-manager module exported by **this** repo —
the repo that owns the renderer owns how it is launched — and interlock imports
it. This is the correct dependency direction and it keeps the unit and the plugin
version-locked to one flake.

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
expects. `packages.default` stays `wl-svg-bg`, and `homeModules.default` (Phase 3)
is the third new output.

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
| `onConfigChanged()` | SVG set → rewrite env file, claim, `systemctl --user restart`. SVG cleared → **release outputs**, `systemctl --user stop` |
| `onExit(sig, reason)` | on `disable` / `uninstall` **only**: `systemctl --user stop`. **No output release — see below** |

### `onExit` cannot release outputs — verified constraint

**Do not add `setWallpaperEnabled` to `onExit`; it is provably a no-op.**

`setWallpaperEnabled` does not act directly — it queues a `ScriptSideEffect`
(`luau_host.cpp:2497`). Side effects reach the shell only via `collectResult` →
`result.sideEffects` (`script_runtime.cpp:942-948`). The `Stop` event path calls
`teardownHost(...)` and **returns before reaching `processEvent`/`collectResult`**
(`script_runtime.cpp:527-537`), and `onExit`'s own result is `(void)`-discarded
(`:815`). So every `setWallpaperEnabled` and `notifyError` issued from `onExit` is
silently dropped.

`runAsync` is unaffected — it spawns immediately rather than queueing — so
`systemctl stop` from `onExit` works. There is no IPC alternative: the wallpaper
IPC surface is only `wallpaper-random/next/previous/get/set`.

Consequences, accepted deliberately:

- **The runtime off-switch is clearing the `svg` setting**, not disabling the
  plugin. `onConfigChanged` side effects do flush, so that path releases the
  outputs and stops the renderer cleanly.
- **Disabling the plugin outright** stops the renderer but leaves its outputs
  yielded, showing noctalia's background until noctalia next restarts. Because
  the managed set is runtime-only, that restart fully self-heals — and in the
  NixOS path a disable edits `config.toml`, which restarts noctalia anyway via
  `X-Restart-Triggers`.

This is arguably a noctalia core bug — any plugin releasing state on disable hits
it, the mpvpaper takeover included. Worth reporting upstream; the workaround
above is what ships regardless.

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

## Phase 3 — `homeModules.default` (this repo)

A new flake output: a home-manager module owning everything about *launching* the
renderer, so no consumer has to know the binary exists.

Options under `programs.wl-svg-bg`:

| Option | Type | Meaning |
|---|---|---|
| `enable` | bool, default false | opt-in, matching interlock convention |
| `svg` | path | the SVG; becomes the unit's fallback when the plugin has never written a choice |
| `package` | package, default `self.packages.….wl-svg-bg` | override point |
| `noctalia` | bool | wire the plugin into noctalia; default auto-detected from whether noctalia's module is imported |

What it declares:

- `systemd.user.services.wl-svg-bg`:
  - `ExecStart = "${cfg.package}/bin/wl-svg-bg --svg \${WL_SVG_BG_SVG}"`
  - `Environment = "WL_SVG_BG_SVG=${cfg.svg}"` — the fallback
  - `EnvironmentFile = "-%h/.local/state/wl-svg-bg/env"` — the plugin's override.
    Confirm at implementation that `EnvironmentFile` wins over `Environment`;
    if not, drop `Environment` and have the module pre-seed the state file.
  - `Restart = "on-failure"`, `PartOf` / `After` the wayland session target
  - `Install.WantedBy` **only when `noctalia` is off**. With noctalia on, the
    plugin is the single lifecycle owner, so there is no boot-time two-surface
    overlap at all.
- When `noctalia` is on, the plugin source and its enablement:
  `plugins.sources += [{ kind = "path"; name = "wl-svg-bg"; location = "${pluginPkg}"; }]`
  and `plugins.enabled += [ "theta/wl-svg-bg" ]`.

**Guarding the noctalia option path.** Setting `programs.noctalia.settings.*` when
noctalia's module is not imported is an evaluation error, and `mkIf` does not
help — it keeps the option path and still fails. Use `lib.optionalAttrs`, which
omits the path entirely. This is the pattern already used (and commented) in
interlock's current `animated-wallpaper.nix`; reuse it rather than rediscovering
it.

## Phase 4 — interlock

`/home/Interlock/modules/pc/animated-wallpaper.nix` keeps its
`animatedWallpaper.enable` / `svgDir` options and its opt-in/default-off
convention, and collapses to:

```nix
imports = [ inputs.wl-svg-bg.homeModules.default ];
programs.wl-svg-bg = { enable = true; svg = "${cfg.svgDir}/wall.svg"; };
```

- **Remove** `niri.settings.spawn-at-startup` — the unit replaces it.
- **Remove** `noctalia.settings.wallpaper.enabled = mkForce false` — the takeover
  is inert without `wallpaper.enabled = true`.
- Interlock no longer names `wallpaper.py`, the binary, or the plugin id.

## Two integration traps in the noctalia wiring

Both bite Phase 3 (the module is what declares the sources), but they surface as
Phase 4 breakage on the consumer, so they are called out separately.

1. **Declaring any `[[plugins.source]]` drops the built-in defaults.**
   `config_validate.cpp:741` seeds `official` + `community` only
   `if (!sourcesConfigured && pc.sources.empty())`. The module must re-declare
   both explicitly alongside the path source, or the consumer silently loses
   every plugin it was getting from the defaults — on Tau that is
   `noctalia/translator`, `alexander/game-launcher`, `noctalia/screen_recorder`
   and `nightwatch75/file-search`.

   This is a genuine wart of putting the source declaration in a library module:
   it has to reassert defaults it does not own. Mitigate by having the module
   append to whatever `plugins.sources` already contains rather than replacing
   it, and re-seed the two defaults only when the resulting list would otherwise
   be the sole entry.
2. **List merge semantics across modules are unverified.**
   `programs.noctalia.settings` is `oneOf [tomlFormat.type str path]`. Cross-module
   attrset merging demonstrably works — interlock's current `mkForce false`
   relies on it — but whether `plugins.enabled` *concatenates* or *last-wins*
   when set from both interlock's `noctalia.nix` and this module decides whether
   those plugins survive. Verify with `nix eval` on the built config before
   relying on it; if it last-wins, the module must instead expose the plugin id
   and source for the consumer to merge in itself.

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
7. Clear the SVG setting → outputs are released, noctalia's own wallpaper returns,
   and the unit stops. (This is the off-switch. Disabling the plugin instead
   stops the unit but leaves the outputs yielded until noctalia restarts — the
   documented, accepted limitation.)
8. The pre-existing noctalia plugins still load (trap 1).
9. Restart noctalia (or rebuild the config, which restarts it via
   `X-Restart-Triggers`) → the wallpaper does **not** reload. This is the property
   systemd was chosen for over `runStream`; if it fails, that decision was wrong.
10. Interlock's `animated-wallpaper.nix` contains no reference to `wallpaper.py`,
    the binary path, or the plugin id.

## Out of scope

- Per-output SVG selection. One SVG on all outputs; `wl-svg-bg` already draws all
  monitors from one process. Add a per-connector setting only if asked.
- A `[[panel]]` entry. The plugin-level `[[setting]]` gives the file picker for
  free.
- `onIpc` handling. A CLI escape hatch is ~3 lines but nothing needs it yet.
- Making the unit name configurable.
- Upstreaming to the noctalia community plugin repo. Worth doing once this is
  proven on Tau; noted in the roadmap doc, not in this design.
