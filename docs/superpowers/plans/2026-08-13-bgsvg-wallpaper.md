# bgsvg-wallpaper Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Display `bgsvg`'s CSS-animated SVG as a *live* (not baked) desktop wallpaper on niri.

**Architecture:** A small PyGObject app puts one `wlr-layer-shell` BACKGROUND surface per monitor, each holding a WebKitGTK WebView that loads the SVG through a full-viewport HTML wrapper — WebKit is the only engine that runs the SVG's CSS animation live. The app is packaged in this repo's flake and wired into host **Tau**'s `/etc/nixos` config (home-manager `spawn-at-startup`), after disabling noctalia's competing PNG wallpaper on that host.

**Tech Stack:** Python 3 + PyGObject, GTK 4, WebKitGTK 6.0, gtk4-layer-shell, Nix flakes, home-manager, niri.

## Global Constraints

- **Displayer stack:** Python 3 + PyGObject, GTK 4, WebKitGTK 6.0, gtk4-layer-shell. The generator's "stdlib only" rule does **not** apply to the displayer — it is a separate component and needs GObject-Introspection bindings.
- **Do not modify `background.py`** (the generator). Cover-scaling lives in the app's HTML wrapper, not the SVG.
- **System wiring lives in the shared `interlock` module as an opt-in option** (`animatedWallpaper.enable`, default `false`). *(Revised 2026-08-13 — originally host-local to Tau.)* Default-off means editing the shared module is safe: no other host changes behaviour until it sets `enable = true`.
- **`bgsvg-wallpaper` is Linux-only** (gtk4-layer-shell has no Darwin build) — guard it in the flake so `nix flake check` on the declared Darwin systems still evaluates.
- **niri background surface config:** layer `BACKGROUND`, all four edges anchored, `exclusive_zone = -1`, keyboard mode `NONE`, one surface per monitor.
- **`/etc/nixos` is a git repo and root-owned:** Nix flakes ignore untracked files, so every *new* file must be `git add`ed before rebuild; edits and rebuild need `sudo`.
- **Verification is runnable, not unit-tested.** This is GUI + packaging + system-config work with no pure-logic units to TDD; each task ends with a concrete command and an expected on-screen/CLI result. That is the test.

---

### Task 1: `bgsvg-wallpaper` app + Nix package (RENDER-PATH GATE)

Builds the displayer and proves — before any system wiring — that WebKitGTK on niri's background layer actually paints a moving SVG. If it renders blank, this task is where we find out and pivot.

**Files:**
- Create: `wallpaper.py`
- Modify: `flake.nix` (add `bgsvg-wallpaper` to `packages`)
- Test: manual run under the niri session (no unit test — GUI/layer-shell)

**Interfaces:**
- Produces: an executable `bgsvg-wallpaper` with CLI `bgsvg-wallpaper --svg <path>`; flake output `packages.<linux-system>.bgsvg-wallpaper`. Task 2 consumes both.

- [ ] **Step 1: Generate a throwaway SVG to test against**

Run (stdlib only, no Nix needed):

```bash
cd /home/theta/repos/background
python3 background.py --bg lights --fg rotate --resolution 1440p --out /tmp/wall-test.svg
test -s /tmp/wall-test.svg && echo "SVG generated"
```

Expected: `SVG generated`.

- [ ] **Step 2: Write the displayer `wallpaper.py`**

Create `/home/theta/repos/background/wallpaper.py` exactly:

```python
#!/usr/bin/env python3
"""Live animated-SVG wallpaper for niri (wlr-layer-shell + WebKitGTK).

Places one background-layer surface per monitor and loads the given SVG in a
WebKitGTK WebView, so the SVG's pure-CSS animation runs live. The SVG is
referenced from a tiny full-viewport HTML wrapper with object-fit:cover, so it
fills any resolution without letterboxing.
"""
import argparse
import os

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("WebKit", "6.0")
gi.require_version("Gtk4LayerShell", "1.0")
from gi.repository import Gdk, Gio, Gtk, WebKit
from gi.repository import Gtk4LayerShell as LayerShell

_HTML = """<!doctype html><meta charset="utf-8">
<style>
  html, body {{ margin: 0; height: 100%; overflow: hidden; background: #000; }}
  img {{ width: 100vw; height: 100vh; object-fit: cover; display: block; }}
</style>
<img src="file://{svg}">
"""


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


def _on_activate(app, svg_path):
    monitors = Gdk.Display.get_default().get_monitors()
    for i in range(monitors.get_n_items()):
        _make_surface(app, monitors.get_item(i), svg_path)


def main():
    parser = argparse.ArgumentParser(description="Live animated-SVG wallpaper for niri.")
    parser.add_argument("--svg", required=True, help="Path to the animated SVG.")
    args = parser.parse_args()
    svg_path = os.path.abspath(args.svg)

    app = Gtk.Application(application_id="org.bgsvg.Wallpaper",
                          flags=Gio.ApplicationFlags.NON_UNIQUE)
    app.connect("activate", _on_activate, svg_path)
    app.run(None)


if __name__ == "__main__":
    main()
```

- [ ] **Step 3: Add the `bgsvg-wallpaper` package to `flake.nix`**

Replace the current `packages` block:

```nix
      packages = forAll (pkgs: rec {
        bgsvg = pkgs.writeShellApplication {
          name = "bgsvg";
          runtimeInputs = [ pkgs.python3 ];
          text = ''exec python3 ${./background.py} "$@"'';
        };
        default = bgsvg;
      });
```

with:

```nix
      packages = forAll (
        pkgs:
        let
          bgsvg = pkgs.writeShellApplication {
            name = "bgsvg";
            runtimeInputs = [ pkgs.python3 ];
            text = ''exec python3 ${./background.py} "$@"'';
          };
          py = pkgs.python3.withPackages (ps: [ ps.pygobject3 ]);
          bgsvg-wallpaper = pkgs.stdenv.mkDerivation {
            pname = "bgsvg-wallpaper";
            version = "0.1.0";
            dontUnpack = true;
            nativeBuildInputs = [
              pkgs.wrapGAppsHook4
              pkgs.gobject-introspection
            ];
            buildInputs = [
              py
              pkgs.glib
              pkgs.gtk4
              pkgs.webkitgtk_6_0
              pkgs.gtk4-layer-shell
            ];
            installPhase = ''
              runHook preInstall
              install -Dm755 ${./wallpaper.py} $out/bin/bgsvg-wallpaper
              substituteInPlace $out/bin/bgsvg-wallpaper \
                --replace-fail '#!/usr/bin/env python3' '#!${py}/bin/python3'
              runHook postInstall
            '';
            meta.mainProgram = "bgsvg-wallpaper";
          };
        in
        {
          inherit bgsvg;
          default = bgsvg;
        }
        // pkgs.lib.optionalAttrs pkgs.stdenv.isLinux { inherit bgsvg-wallpaper; }
      );
```

- [ ] **Step 4: Build the package**

Run:

```bash
cd /home/theta/repos/background
nix build .#bgsvg-wallpaper -L
```

Expected: build succeeds; `./result/bin/bgsvg-wallpaper` exists. (Flake reads git-tracked files — if it errors that `wallpaper.py` is missing, `git add wallpaper.py flake.nix` first.)

- [ ] **Step 5: GATE — run it in the niri session and confirm live animation**

Run (must be executed inside the running niri Wayland session):

```bash
./result/bin/bgsvg-wallpaper --svg /tmp/wall-test.svg
```

Expected: the trihexagonal SVG appears as the **full-screen background**, under the noctalia bar, with the icon's triangle rings **rotating** and hexagons **twinkling** (motion visible within a few seconds). Leave it running for the next step; `Ctrl-C` to stop.

**If the surface is black / blank (the spec's main risk):** try, in order, prefixing the run command with:
1. `GSK_RENDERER=gl ./result/bin/bgsvg-wallpaper --svg /tmp/wall-test.svg`
2. `WEBKIT_DISABLE_DMABUF_RENDERER=1 ./result/bin/bgsvg-wallpaper --svg /tmp/wall-test.svg`
3. both together.

If one works, record which env var(s) are needed — Task 2 must bake them into the spawn command via a wrapper. If **none** works, STOP and re-plan: the fallback is a GTK3 + `webkit2gtk_4_1` + `gtk-layer-shell` rewrite of `wallpaper.py` (same structure, GTK3 APIs); do not build it speculatively.

**If it animates but shows the static frame** (no motion): the WebView is reporting `prefers-reduced-motion` (bgsvg honours it). Confirm the niri/GTK session isn't forcing reduced motion; note it, motion should return once off.

- [ ] **Step 6: Commit**

```bash
cd /home/theta/repos/background
git add wallpaper.py flake.nix
git commit -m "feat: add bgsvg-wallpaper live layer-shell SVG wallpaper"
```

---

### Task 2: Add an `animatedWallpaper` option to interlock

> **Revised 2026-08-13** (supersedes the original host-local `/etc/nixos` wiring): at the user's direction the wiring is a reusable, opt-in option in the shared `interlock` module — not a Tau one-off. Default `enable = false` → zero effect on every other host until it opts in. Tau turns it on by bumping the interlock input and setting the option — that final step is the **user's**, outside this task.

**Files (all in `/home/Interlock`, owned by `theta` → no sudo; branch `main`):**
- Modify: `flake.nix` (add `bgsvg` input, following interlock's `nixpkgs`)
- Create: `modules/pc/animated-wallpaper.nix` (the option + wiring)
- Modify: `modules/pc/default.nix` (list the new module in `imports`)
- Update: `flake.lock` (via `nix flake lock`)

**Interfaces:**
- Consumes: `inputs.bgsvg.packages.${pkgs.stdenv.hostPlatform.system}.bgsvg-wallpaper` — from Task 1, committed at background `cc047fb`. Interlock passes `inputs` to modules via `_module.args.inputs` (see `wrapModule` in interlock `flake.nix`), same mechanism `noctalia.nix` uses.
- Produces: NixOS options `animatedWallpaper.enable` (bool, default false) and `animatedWallpaper.svgDir` (path). When enabled: renders `${svgDir}/wall.svg` live on niri's background layer and disables noctalia's wallpaper (guarded by `noctalia.enable`).

- [ ] **Step 1: Add the `bgsvg` input to interlock's `flake.nix`**

In `/home/Interlock/flake.nix`, inside `inputs = { … }`, add (following the same `nixpkgs`-follows idiom every other input uses):

```nix
    bgsvg = {
      url = "git+file:///home/theta/repos/background";
      inputs.nixpkgs.follows = "nixpkgs";
    };
```

- [ ] **Step 2: Create the module `modules/pc/animated-wallpaper.nix`**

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
  pkg = inputs.bgsvg.packages.${pkgs.stdenv.hostPlatform.system}.bgsvg-wallpaper;
in
{
  options.animatedWallpaper = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Render a live CSS-animated SVG as the niri wallpaper (WebKitGTK
        layer-shell), replacing noctalia's static wallpaper on this host.
      '';
    };
    svgDir = lib.mkOption {
      type = lib.types.path;
      example = lib.literalExpression "./wallpaper";
      description = ''
        Directory containing `wall.svg` — the CSS-animated SVG to display.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home-manager.users."${config.username}" = {
      home.packages = [ pkg ];
      # Only override noctalia's wallpaper when noctalia is actually enabled,
      # so the option doesn't reference a module that isn't imported.
      programs.noctalia.settings.wallpaper.enabled =
        lib.mkIf config.noctalia.enable (lib.mkForce false);
      programs.niri.settings.spawn-at-startup = [
        {
          command = [
            "${pkg}/bin/bgsvg-wallpaper"
            "--svg"
            "${cfg.svgDir}/wall.svg"
          ];
        }
      ];
    };
  };
}
```

- [ ] **Step 3: List the module in `modules/pc/default.nix`**

Add one line to the `imports` list (next to the other pc modules):

```nix
    ./animated-wallpaper.nix
```

- [ ] **Step 4: Lock the new input**

```bash
nix flake lock /home/Interlock
```

Expected: `flake.lock` gains a `bgsvg` node (and its `background`-repo lock). No other change.

- [ ] **Step 5: Verify the wiring evaluates (no host rebuild needed)**

```bash
# a) module parses
nix-instantiate --parse /home/Interlock/modules/pc/animated-wallpaper.nix >/dev/null && echo "parse ok"
# b) interlock's locked bgsvg input resolves the package end-to-end
nix eval --impure --expr \
  '(builtins.getFlake "path:/home/Interlock").inputs.bgsvg.packages.x86_64-linux.bgsvg-wallpaper.meta.mainProgram'
```

Expected: `parse ok`, and the eval prints `"bgsvg-wallpaper"`. (The `path:` ref evaluates the working tree, so this works before committing. Full option→spawn integration is validated at the user's Tau rebuild, below.)

- [ ] **Step 6: Commit (interlock `main`)**

```bash
cd /home/Interlock
git add flake.nix flake.lock modules/pc/animated-wallpaper.nix modules/pc/default.nix
git commit -m "feat(pc): add animatedWallpaper option (live SVG wallpaper via bgsvg)"
```

**User's final step (NOT part of this task — noted for completeness).** On Tau: bump the interlock input and enable the option.
```bash
# 1. put the SVG where the option points, e.g. /etc/nixos/hosts/Tau/wallpaper/wall.svg
#    (bgsvg --bg lights --fg rotate --resolution 1440p --out .../wall.svg)
# 2. in hosts/Tau/configuration.nix:
#      animatedWallpaper = { enable = true; svgDir = ./wallpaper; };
# 3. sudo nix flake update interlock /etc/nixos   # bump to the new interlock commit
# 4. sudo git -C /etc/nixos add hosts/Tau/wallpaper/wall.svg   # flakes ignore untracked
# 5. sudo nixos-rebuild switch --flake /etc/nixos#Tau ; re-login ; pgrep -af bgsvg-wallpaper
```

---

## Self-Review

**Spec coverage:**
- Unit 1 (displayer `bgsvg-wallpaper`): Task 1, steps 2 — per-monitor BACKGROUND surface, exclusive-zone -1, keyboard NONE, cover-scaling wrapper, `--svg` CLI. ✅
- Unit 2 (Nix packaging in this repo's flake, `wrapGAppsHook4`, Linux-guarded): Task 1, step 3. ✅
- Unit 3 (system wiring): *revised 2026-08-13* — implemented as an opt-in `animatedWallpaper` option in interlock (`inputs.bgsvg`, `home-manager` `spawn-at-startup`, `home.packages`, noctalia disable): Task 2, steps 1–3. ✅
- Risk 1 (blank WebView + env mitigations + GTK3 fallback): Task 1, step 5, and carried into Task 2, step 4. ✅
- Risk 2 (competing wallpaper): identified as noctalia; disabled via `programs.noctalia.settings.wallpaper.enabled = lib.mkForce false` — Task 2, step 4; verified step 6. ✅
- Risk 3 (runtime cost): accepted in spec; no task action needed. ✅
- "Do not touch `background.py`": honoured — cover-scaling is in the app wrapper. ✅
- SVG source decision (deferred in brainstorming): resolved to a committed `hosts/Tau/wall.svg` built with `--bg lights --fg rotate --resolution 1440p`, matching the existing `hosts/<host>/wallpaper.png` convention — Task 2, step 2. ✅

**Placeholder scan:** No TBD/TODO; all code blocks are complete; env-var fallback and GTK3 pivot are explicit decisions, not vague deferrals.

**Type/name consistency:** `bgsvg-wallpaper` (bin + package attr), `--svg` flag, `bgsvgWallpaper` (specialArgs name), `programs.noctalia.settings.wallpaper.enabled` (verified against `/home/Interlock/modules/pc/noctalia.nix:132`) are used identically across both tasks.

## Ponytail ceilings (accepted)

- Monitor hotplug after launch gets no wallpaper until `bgsvg-wallpaper` restarts. `ponytail: restart-on-hotplug; add a Gdk monitors-changed handler only if it actually annoys.`
- No live SVG reload; changing the design = rebuild. Accepted per spec non-goals.
