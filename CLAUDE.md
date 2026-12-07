# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

`wl-svg-bg` renders an SVG — **including its live CSS animation** — on the Wayland background layer, via a WebKitGTK WebView placed on a `wlr-layer-shell` surface. It is the display half for `svg_builder`'s output, but works with any SVG. WebKit is used because it is the only renderer that runs an SVG's CSS animation live; a normal wallpaper tool would rasterize one frozen frame.

## Commands

```sh
nix build                                 # default package = wl-svg-bg; runs cargo test and the link-order check
nix run . -- --svg /path/to/wall.svg      # or: ./result/bin/wl-svg-bg --svg …
nix run . -- --project "${XDG_CONFIG_HOME:-$HOME/.config}/wallpaper.studio.ui/active.json"
nix build .#noctalia-plugin --no-link     # the noctalia plugin directory
nix flake check                           # builds the package, evaluates both home-manager modules
nix develop                               # every tool the hooks use; entering it once installs the hooks
.githooks/pre-commit                      # fast gates: formatters, clippy, every linter
.githooks/pre-push                        # pre-commit + cargo test, the Lua test, cargo deny, nix flake check
nix develop -c cargo test                 # the Rust unit tests alone
```

`--no-link` on the plugin build matters: without it, `nix build .#noctalia-plugin` repoints `./result` at the plugin directory, which has no `bin/`, and `./result/bin/wl-svg-bg` then fails with a confusing "No such file".

`git add` a new file before any `nix` command needs it. A flake's source is the git tree, so an untracked `src/foo.rs` does not exist to `nix build` or `nix develop`.

The renderer must run **inside a running wlr-layer-shell Wayland session** (niri, sway, Hyprland, …); the build, `nix flake check`, both hooks and every test run anywhere. `cargo test` covers the pure half: `plan`, `page`, the CLI definition. `surface.rs` is GUI + layer-shell and has no test; verify by running it and confirming stderr shows **no** `layer surface` / `not a layer` warnings and the SVG fills the background rather than opening as a window. To see pixels without touching the live desktop, run it in a throwaway compositor: `WLR_BACKENDS=headless WLR_RENDERER=pixman sway -c /dev/null` under a private `XDG_RUNTIME_DIR` (a short path — a socket path caps at 108 bytes), then `grim`. Two captures a second apart must differ, or the animation is not running.

## Quality gates

The hooks are the checks, and CI is the hooks: `.github/workflows/ci.yml` installs Nix and runs `.githooks/pre-push`, which runs `.githooks/pre-commit` first. **Add a check to a hook, never to the workflow**, or the two drift apart. Both scripts re-execute themselves under `nix develop` when `$WL_SVG_BG_DEVSHELL` is unset, so they work from any shell; a new tool goes into `devShells.default` in the same change that calls it.

Every tracked file type has a gate — the table is in `docs/superpowers/specs/2026-12-06-rust-rewrite-design.md` — and a new file type needs one added. Rust lint policy is declarative: levels in `Cargo.toml`'s `[lints]`, thresholds in `clippy.toml` (cognitive complexity 10, 40 lines per function, 4 arguments, nesting 3), and the hook's `-D warnings` is what turns them into errors. `unsafe` is forbidden, which is also why no test sets an environment variable — that is `unsafe` since edition 2024 — and the `WL_SVG_BG_SVG` fallback is tested by setting the environment on a child process instead.

## Architecture

The Rust crate in `src/` is the renderer and the only part that draws; `flake.nix` packages it alongside the noctalia plugin (`packages.noctalia-plugin`) and the two home-manager modules described below. `input.rs` parses and preflights the CLI input; `main.rs` starts the `gtk::Application`; `plan.rs` diffs the monitors that exist against the surfaces held; `page.rs` builds the HTML wrapper; `surface.rs` is the GTK shell that applies the plan on every hotplug. For each connected monitor it creates a `gtk::ApplicationWindow`, places it on the **BACKGROUND** layer via `gtk4-layer-shell` (all four edges anchored, `exclusive_zone = -1`, keyboard `NONE`), and fills it with a `webkit6::WebView`. The SVG is loaded through a tiny full-viewport HTML wrapper (`object-fit: cover`) so any resolution/aspect fills without letterboxing; the selected file is validated before GTK starts, and its path is percent-encoded into the wrapper's `file://` URI.

**Patch Bay projects** are read and validated once, before taking over a monitor. Restart after Save; sensor changes do not need a restart. `input.rs` selects one mode (`--project` overrides the SVG environment fallback). With cables, `playback.rs` samples once a second using the editor repository's shared library, which applies Design fallback for unavailable readings and suppresses unchanged scenes. One generated SVG feeds all ready views using the shared phase-preserving updater. New monitors get the latest picture even with no cables. Arbitrary SVG files stay in the image wrapper; only project renders enter the inline stage. The Noctalia picker sets `WL_SVG_BG_INPUT`, which selects the mode by extension. Explicit flags win; the legacy SVG environment fallback remains last.

To verify live playback, build the sibling editor and run `bash tests/project-wayland.sh` in the player dev shell with `sway`, `swaymsg`, `grim`, `python3`, and `dbus-run-session` on PATH. The test owns a private session, saves a fixture through the editor, and checks speed/phase, hotplug, and restart semantics without modifying the desktop.

**The load-order gotcha (handled by the linker — know it before touching dependencies).** `gtk4-layer-shell` must be loaded *before* `libwayland-client`, or it can't interpose the Wayland connection and GTK silently falls back to a **normal toplevel window** instead of a background surface. **If the wallpaper ever opens as a floating window, this is the first suspect** — run the binary and look for `Failed to initialize layer surface … linked after libwayland`.

**One** mechanism, and it is link order. The binary names `libgtk4-layer-shell` as a direct `DT_NEEDED`, because the `gtk4-layer-shell` crate links it, while `libwayland-client` is reached only through `libgtk-4`. The loader resolves symbols breadth-first, every direct dependency before any transitive one, so the shim wins. No line of source arranges this, which is exactly why it has a tripwire: `flake.nix`'s `postInstall` prints the load order (`LD_TRACE_LOADED_OBJECTS=1`, what `ldd` does) and fails the build unless the shim precedes libwayland. Measured on the built binary: position 14 against 75.

What would break it is a dependency that makes `libwayland-client` a *direct* `DT_NEEDED` ahead of the shim, which any crate that links libwayland itself could do. The tripwire catches that at build time; the fix is a `build.rs` emitting `cargo:rustc-link-lib=gtk4-layer-shell`, which puts the shim first on the link line.

There is deliberately **no `LD_PRELOAD` wrapper and no `dlopen`**. The Python renderer this replaced needed `ctypes.CDLL(…, RTLD_GLOBAL)` above its `gi` import, plus a Nix substitution of the soname, because PyGObject loads libwayland first. A linked binary has no such problem to solve. **Do not re-add either.**

**Packaging.** `rustPlatform.buildRustPackage` with `cargoLock.lockFile`; `pkg-config` finds `gtk4`, `webkitgtk_6_0` and `gtk4-layer-shell`, and `wrapGAppsHook4` still wraps the binary for GIO modules and schemas. `src` is a `fileset` of `Cargo.toml`, `Cargo.lock` and `src/` only, so editing a doc or the plugin does not rebuild the renderer; the version is read from `Cargo.toml`. There is no crane, so dependencies recompile whenever the crate's sources change. Linux-only (`systems = x86_64/aarch64-linux`). WebKit needs `allow_file_access_from_file_urls(true)` for the `file:`-based wrapper to load the `file://` SVG. `Cargo.toml` enables gtk4's `v4_10` feature for webkit6's sake, not ours: webkit6 0.6 names `gtk::Accessible` without enabling the feature that defines it, and does not compile otherwise.

**The noctalia plugin.** `noctalia-plugin/wl-svg-bg/` is a Luau `[[service]]` plugin (`plugin_api = 17`) that calls `noctalia.setWallpaperEnabled(connector, false)` so noctalia tears down its own Background surface on the outputs this renderer owns, and drives the `wl-svg-bg.service` user unit that `homeModules.default` declares. The renderer itself stays noctalia-agnostic — the crate never learns noctalia exists, and `--svg` keeps working standalone.

That directory is also the **submission unit** for `noctalia-dev/community-plugins` (the official repo does not accept third-party plugins), so it must stay self-contained: `plugin.toml`, `service.luau`, `README.md`, `thumbnail.webp` (960×540), `translations/en.json`, `examples/aurora.svg`. Never commit `catalog.toml` — the store generates it.

**When no unit is declared**, which is every install that is not home-manager's, `service.luau` falls back to `systemd-run --user --collect --unit=wl-svg-bg -p Restart=on-failure -p EnvironmentFile=…`. It does **not** write a unit file or run `daemon-reload` — a plugin installing units behind the user's back is what gets a store PR rejected. The selected path rides in `EnvironmentFile`, never on the command line. Both units use `Type=notify`: the Rust player validates the selection and initializes GTK before sending `READY=1`; only then may the plugin claim outputs. `noctalia.commandExists("wl-svg-bg")` gates the fallback so a missing renderer notifies and returns the outputs instead of leaving a black screen. Tests 14–16 cover all three paths.

**Two home-manager modules, deliberately.** `homeModules.default` declares only the unit. `homeModules.noctalia` imports it and adds the plugin registration. They are split because one module cannot conditionally shape `programs.noctalia.*` from a boolean living at `programs.wl-svg-bg.*`: `optionalAttrs` must force the condition to know whether the `programs` key exists, but that condition is part of the value being computed — infinite recursion for any value — while `mkIf` registers a definition against `programs.noctalia` even when false, erroring for anyone without noctalia. **Do not re-merge them.**

**Five traps worth not rediscovering.**
1. noctalia's externally-managed set is runtime-only and clears on restart, so the service re-claims from its script body rather than from `onEnable` (which fires only on explicit enable).
2. Side effects issued from `onExit` are silently discarded by the host, so `setWallpaperEnabled` cannot release outputs there — clearing the plugin's `svg` setting is the supported off-switch.
3. The plugin-source config key is **`plugins.source`, singular** (`config_validate.cpp:739`). `sources` is the C++ struct field name, not the TOML key; writing it validates with only a warning and is then ignored, so nothing loads and nothing starts.
4. Declaring any source drops noctalia's built-in `official`/`community` defaults, so `noctalia-module.nix` re-asserts them.
5. **The SVG is runtime state, not declarative state.** `programs.wl-svg-bg.svg` defaults to null and is expected to stay that way whenever the plugin is in play: `plugin.toml` declares `svg` with `default = ""`, `service.luau` takes its "no SVG selected" branch on that value — notify, claim nothing, start nothing — and the user picks a file from the plugin's settings page, at which point `onConfigChanged` starts the renderer. An empty first boot is the designed state, **not** a bug to fix by re-adding a seed. `noctalia-module.nix` still seeds `plugin_settings."theta/wl-svg-bg".svg`, but only `mkIf (cfg.enable && cfg.svg != null)`, i.e. only for someone who deliberately pinned one in Nix. Seeding it unconditionally is what the old design did, and it broke the trap 2 off-switch: clearing the field stopped the wallpaper, then the next rebuild re-asserted the seed and turned it back on. The two knobs are not redundant — `cfg.svg` feeds the unit's `Environment=`, which `EnvironmentFile` shadows the moment the plugin writes `~/.local/state/wl-svg-bg/env`. Without the plugin, `cfg.svg` becomes mandatory (asserted in `home-module.nix`), since nothing else can supply one.

Corollary: a *declarative* SVG change must reach an already-running renderer, and `EnvironmentFile` beats `Environment` permanently, so `service.luau` compares the env file's current content with what it is about to write — `restart` when they differ, `start` when they do not. That is what keeps a plain `systemctl --user restart noctalia` from reloading the wallpaper while a rebuild still does.

See the spec for the source references.
