# Live animated-SVG wallpaper on niri — design

- **Date:** 2026-08-12
- **Host:** Tau (niri, Wayland, NixOS flake + home-manager via the `interlock` input)
- **Status:** approved design, pending spec review

## Goal

Use the CSS-animated SVG produced by `bgsvg` (this repo) as a **live** desktop
wallpaper on niri — the animation interpreted in place, not pre-rasterized and
not baked into a video.

## Key constraint (why this shape is forced)

The SVGs emit **pure CSS animation** (`scan`, `lights`, `rotate`). No standalone
SVG rasterizer interprets CSS animation: `librsvg` (GTK / `rsvg-convert`),
`resvg`, QtSvg, and Cairo all parse CSS for *static* styling only and render one
frozen frame. SMIL wouldn't help (same renderers ignore it) and the generator
emits CSS regardless. **Only a web engine (WebKit / Blink / Gecko) renders the
animation live.**

niri draws no wallpaper itself; the background is owned by a `wlr-layer-shell`
client. So the wallpaper must be **a layer-shell client backed by a web engine**.
WebKitGTK is the lightest embeddable one. No turnkey tool does this for niri, so
it is a small app we own.

This is approach **B** from brainstorming. A (pre-rendered video loop via
`mpvpaper`) and C (native GLSL via `glpaper`) were rejected: both discard live
SVG interpretation, which is the explicit requirement.

## Non-goals (YAGNI)

- Live file-watch / hot reload — `--svg` + restart the spawn covers it.
- Per-monitor different SVGs, playlist/cycling, config file.
- Interactivity — the wallpaper takes no input.

## Architecture

Three units, each independently understandable and testable.

### 1. `bgsvg-wallpaper` — the displayer

A single ~40-line PyGObject script. Behavior:

- Enumerate connected monitors (`Gdk.Display.get_monitors()`).
- For **each** monitor, create a `Gtk.ApplicationWindow` and, via
  `gtk4-layer-shell`, place it:
  - layer = `BACKGROUND`
  - anchor = all four edges (fills the output)
  - exclusive zone = `-1` (ignore bars/panels; fill under them)
  - keyboard interactivity = `NONE`
  - bind to that specific monitor
- Embed a `WebKit.WebView` filling the window; load the SVG.
- **Cover-scaling:** load a tiny inline HTML wrapper
  (`html,body{margin:0;height:100%} svg/img{width:100vw;height:100vh}`,
  `object-fit: cover` / `preserveAspectRatio … slice`) so the SVG fills any
  resolution/aspect without letterboxing. WebKit runs the SVG's CSS animation.
- CLI: `--svg PATH` (required). Nothing else.

**Interface:** `bgsvg-wallpaper --svg /path/to/wall.svg`. Depends on: GTK4,
WebKitGTK-6.0, gtk4-layer-shell (GI typelibs).

### 2. Nix packaging — in *this repo's* flake

Add `packages.<system>.bgsvg-wallpaper` next to the existing `bgsvg`:

- A derivation (not `writeShellApplication` — GI typelibs need real wrapping):
  `python3` + `pygobject3`, built/wrapped with `wrapGAppsHook4` and
  `gobject-introspection`, with `gtk4`, `webkitgtk_6_0`, `gtk4-layer-shell` on
  `GI_TYPELIB_PATH` and in `buildInputs`.
- Keep `bgsvg` (generator) unchanged; the two share the flake only.

### 3. System wiring — opt-in `interlock` module option

> **Revised 2026-08-13** (supersedes the original host-local `/etc/nixos` wiring). At the user's direction the wiring is a reusable, opt-in option in the shared `interlock` module rather than a Tau one-off. `/home/Interlock` is owned by `theta`.

- `interlock/flake.nix`: add `bgsvg` as an input (following interlock's
  `nixpkgs`), so `inputs.bgsvg.packages.<sys>.bgsvg-wallpaper` is available to
  modules (via `wrapModule`'s `_module.args.inputs`, same path `noctalia.nix` uses).
- New `interlock/modules/pc/animated-wallpaper.nix`, listed in
  `modules/pc/default.nix`. Options:
  - `animatedWallpaper.enable` (bool, default **false** → no effect on any host
    until it opts in).
  - `animatedWallpaper.svgDir` (path — directory holding `wall.svg`).
  - When enabled, in `home-manager.users.<username>`: `home.packages` gets the
    package; `programs.niri.settings.spawn-at-startup` (additive) spawns
    `bgsvg-wallpaper --svg ${svgDir}/wall.svg`; and
    `programs.noctalia.settings.wallpaper.enabled = mkForce false` (guarded by
    `noctalia.enable`).
- Tau turns it on by bumping the interlock input and setting
  `animatedWallpaper = { enable = true; svgDir = ./wallpaper; }` (with
  `wall.svg` inside that dir). This is the user's final step, done after the
  interlock change lands.

Editing the shared `interlock/modules/pc/*` is safe here **because the option
is default-off** — no other PC's behaviour changes until it sets `enable`.

## Integration risks & mitigations

1. **Blank WebView.** `gtk4-layer-shell` + WebKitGTK-6 can render black on some
   GTK4 renderer/DMABUF combinations. Mitigations, in order: env
   `GSK_RENDERER=gl`, then `WEBKIT_DISABLE_DMABUF_RENDERER=1`. Proven fallback if
   both fail: **GTK3 + `webkit2gtk_4_1` + `gtk-layer-shell`** (the path most
   wlroots web-widgets use). **The plan opens with a ~10-line spike that must
   show a moving SVG on the background layer before anything else is built.**
2. **Competing wallpaper.** Stylix (`wallpaperPath`) and/or noctalia may already
   draw on the background layer → cover or z-fight our surface. Resolve before
   wiring: confirm what currently paints the niri background and disable it (or
   confirm ours composites above it). This is a *verification* step, not a blind
   edit.
3. **Runtime cost.** WebKit repaints continuously while animating — real but
   modest CPU/GPU (GPU-composited). Accepted: it is the cost of live-not-baked.
   If it ever bites, `bgsvg` can lengthen animation periods to cut repaint rate.

## Verification

- **Spike (gate):** minimal script → animated SVG visibly moving on Tau's
  background layer, under bars/noctalia. Proves the renderer path before build.
- **App:** launches per-monitor, fills each output, cover-scaled, no input
  stealing, survives monitor hotplug reasonably (best-effort; restart acceptable).
- **Nix:** `nix build .#bgsvg-wallpaper` produces a runnable wrapper with typelibs
  resolved (no `Namespace ... not available` at runtime).
- **System:** after rebuild, wallpaper appears at login via `spawn-at-startup`;
  no second wallpaper underneath/on top.

## Deliberately skipped

File-watch reload, per-monitor SVGs, playlist, config file. Add when actually
missed.
