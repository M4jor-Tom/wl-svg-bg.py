# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

`wl-svg-bg` renders an SVG — **including its live CSS animation** — on the Wayland background layer, via a WebKitGTK WebView placed on a `wlr-layer-shell` surface. It is the display half for `svg_builder`'s output, but works with any SVG. WebKit is used because it is the only renderer that runs an SVG's CSS animation live; a normal wallpaper tool would rasterize one frozen frame.

## Commands

```sh
nix build                                 # default package = wl-svg-bg
nix run . -- --svg /path/to/wall.svg      # or: ./result/bin/wl-svg-bg --svg …
nix build .#noctalia-plugin --no-link     # the noctalia plugin directory
nix flake check                           # evaluates both home-manager modules
nix build && ./result/bin/wl-svg-bg --self-check
nix shell nixpkgs#lua5_1 -c lua noctalia-plugin/tests/test_service.lua
```

`--no-link` on the plugin build matters: without it, `nix build .#noctalia-plugin` repoints `./result` at the plugin directory, which has no `bin/`, and the `--self-check` line below then fails with a confusing "No such file".

The renderer must run **inside a running wlr-layer-shell Wayland session** (niri, sway, Hyprland, …); the build, `nix flake check`, `--self-check` and the Lua test above all run anywhere. There is no test suite (it's GUI + layer-shell); verify by running it and confirming stderr shows **no** `layer surface` / `not a layer` warnings and the SVG fills the background rather than opening as a window.

## Architecture

`wallpaper.py` is the renderer and the only part that draws; `flake.nix` packages it alongside the noctalia plugin (`packages.noctalia-plugin`) and the two home-manager modules described below. For each connected monitor it creates a `Gtk.ApplicationWindow`, places it on the **BACKGROUND** layer via `gtk4-layer-shell` (all four edges anchored, `exclusive_zone = -1`, keyboard `NONE`), and fills it with a `WebKit.WebView`. The SVG is loaded through a tiny full-viewport HTML wrapper (`object-fit: cover`) so any resolution/aspect fills without letterboxing; `--svg` is validated before launch.

**The load-order gotcha (already fixed — do not remove).** `gtk4-layer-shell` must be loaded *before* `libwayland-client`, or it can't intercept the Wayland connection and GTK silently falls back to a **normal toplevel window** instead of a background surface. PyGObject imports `Gtk` (which pulls in libwayland) before `Gtk4LayerShell`, so the only lever is `LD_PRELOAD`, which has to be set before the process starts. **If the wallpaper ever opens as a floating window, this preload is the first suspect** — run the binary and look for `Failed to initialize layer surface … linked after libwayland`.

**One** mechanism, two spellings of its argument:
- `wallpaper.py` does `ctypes.CDLL("libgtk4-layer-shell.so.0", mode=ctypes.RTLD_GLOBAL)` above the `gi` import (it must run before it). **`RTLD_GLOBAL` is load-bearing**: ctypes' default `RTLD_LOCAL` never joins the lookup scope, libwayland-client keeps the symbols, and you get a floating window.
- A bare soname resolves on every distro but **not** on NixOS, where the store path is on no loader search path. So `flake.nix`'s `substituteInPlace` rewrites that string literal to the absolute store path at install time. Same call, same code path, one argument that varies. `--replace-fail` is deliberate: if the literal ever drifts, the build fails loudly instead of silently shipping a floating window.

There is deliberately **no `LD_PRELOAD` wrapper**. An earlier design had `preFixup` inject one for Nix while the `CDLL` covered other distros — two mechanisms, each covering one platform, neither covering the other. The substitution collapses them into one. **Do not re-add the preload.**

Verified by `dladdr` on `wl_proxy_marshal_flags`, run inside the built package with `gi` imported and no `LD_PRELOAD` set anywhere: `RTLD_LOCAL` → `libwayland-client.so.0` (broken), `RTLD_GLOBAL` + store path → `libgtk4-layer-shell.so` (correct). A `CDLL` failure is normal, not an error — if the library is genuinely missing, `gi.require_version` reports it far more clearly.

**Packaging.** `wrapGAppsHook4` + `gobject-introspection` supply the GI typelibs (`gtk4`, `webkitgtk_6_0`, `gtk4-layer-shell`); the script's shebang is pinned to the `pygobject3` Python via `substituteInPlace`. Linux-only (`systems = x86_64/aarch64-linux`). WebKit needs `set_allow_file_access_from_file_urls(True)` for the `file://` wrapper to load the `file://` SVG.

**The noctalia plugin.** `noctalia-plugin/wl-svg-bg/` is a Luau `[[service]]` plugin (`plugin_api = 17`) that calls `noctalia.setWallpaperEnabled(connector, false)` so noctalia tears down its own Background surface on the outputs this renderer owns, and drives the `wl-svg-bg.service` user unit that `homeModules.default` declares. The renderer itself stays noctalia-agnostic — `wallpaper.py` never learns noctalia exists, and `--svg` keeps working standalone.

That directory is also the **submission unit** for `noctalia-dev/community-plugins` (the official repo does not accept third-party plugins), so it must stay self-contained: `plugin.toml`, `service.luau`, `README.md`, `thumbnail.webp` (960×540), `translations/en.json`, `examples/aurora.svg`. Never commit `catalog.toml` — the store generates it.

**When no unit is declared**, which is every install that is not home-manager's, `service.luau` falls back to `systemd-run --user --collect --unit=wl-svg-bg -p Restart=on-failure -p EnvironmentFile=…`. It does **not** write a unit file or run `daemon-reload` — a plugin installing units behind the user's back is what gets a store PR rejected. The SVG path rides in `EnvironmentFile`, never on the command line, so paths with spaces survive; `wallpaper.py` reads `$WL_SVG_BG_SVG` when `--svg` is absent, which is what makes that possible. `noctalia.commandExists("wl-svg-bg")` gates the fallback so a missing renderer notifies and returns the outputs instead of leaving a black screen. Tests 14–16 cover all three paths.

**Two home-manager modules, deliberately.** `homeModules.default` declares only the unit. `homeModules.noctalia` imports it and adds the plugin registration. They are split because one module cannot conditionally shape `programs.noctalia.*` from a boolean living at `programs.wl-svg-bg.*`: `optionalAttrs` must force the condition to know whether the `programs` key exists, but that condition is part of the value being computed — infinite recursion for any value — while `mkIf` registers a definition against `programs.noctalia` even when false, erroring for anyone without noctalia. **Do not re-merge them.**

**Five traps worth not rediscovering.**
1. noctalia's externally-managed set is runtime-only and clears on restart, so the service re-claims from its script body rather than from `onEnable` (which fires only on explicit enable).
2. Side effects issued from `onExit` are silently discarded by the host, so `setWallpaperEnabled` cannot release outputs there — clearing the plugin's `svg` setting is the supported off-switch.
3. The plugin-source config key is **`plugins.source`, singular** (`config_validate.cpp:739`). `sources` is the C++ struct field name, not the TOML key; writing it validates with only a warning and is then ignored, so nothing loads and nothing starts.
4. Declaring any source drops noctalia's built-in `official`/`community` defaults, so `noctalia-module.nix` re-asserts them.
5. **The SVG is runtime state, not declarative state.** `programs.wl-svg-bg.svg` defaults to null and is expected to stay that way whenever the plugin is in play: `plugin.toml` declares `svg` with `default = ""`, `service.luau` takes its "no SVG selected" branch on that value — notify, claim nothing, start nothing — and the user picks a file from the plugin's settings page, at which point `onConfigChanged` starts the renderer. An empty first boot is the designed state, **not** a bug to fix by re-adding a seed. `noctalia-module.nix` still seeds `plugin_settings."theta/wl-svg-bg".svg`, but only `mkIf (cfg.enable && cfg.svg != null)`, i.e. only for someone who deliberately pinned one in Nix. Seeding it unconditionally is what the old design did, and it broke the trap 2 off-switch: clearing the field stopped the wallpaper, then the next rebuild re-asserted the seed and turned it back on. The two knobs are not redundant — `cfg.svg` feeds the unit's `Environment=`, which `EnvironmentFile` shadows the moment the plugin writes `~/.local/state/wl-svg-bg/env`. Without the plugin, `cfg.svg` becomes mandatory (asserted in `home-module.nix`), since nothing else can supply one.

Corollary: a *declarative* SVG change must reach an already-running renderer, and `EnvironmentFile` beats `Environment` permanently, so `service.luau` compares the env file's current content with what it is about to write — `restart` when they differ, `start` when they do not. That is what keeps a plain `systemctl --user restart noctalia` from reloading the wallpaper while a rebuild still does.

See the spec for the source references.
