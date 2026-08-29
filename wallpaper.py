#!/usr/bin/env python3
"""Live animated-SVG wallpaper for niri (wlr-layer-shell + WebKitGTK).

Places one background-layer surface per monitor and loads the given SVG in a
WebKitGTK WebView, so the SVG's pure-CSS animation runs live. The SVG is
referenced from a tiny full-viewport HTML wrapper with object-fit:cover, so it
fills any resolution without letterboxing.
"""
import argparse
import ctypes
import os
import sys

# gtk4-layer-shell works by interposing libwayland-client's symbols, so it has
# to enter the global symbol scope before libwayland does — otherwise GTK
# silently opens a normal toplevel window instead of a background surface. That
# is why this sits above the `gi` import, and why RTLD_GLOBAL is load-bearing:
# measured on this stack, ctypes' default RTLD_LOCAL leaves the symbols with
# libwayland-client and the interposition never happens.
#
# This one call is the whole mechanism, on every platform. A bare soname
# resolves through the loader's search path, which covers every distro; on
# NixOS it would not (the store path is on no search path), so flake.nix
# rewrites the literal below to the absolute store path at install time. That
# substitution is the only difference between the two, and it is why there is
# no LD_PRELOAD wrapper any more — one code path, one argument that varies.
#
# A failure is normal, not an error: if gtk4-layer-shell is genuinely missing,
# `gi.require_version` below reports it far more clearly than we could here.
try:
    ctypes.CDLL("libgtk4-layer-shell.so.0", mode=ctypes.RTLD_GLOBAL)
except OSError:
    pass

import gi

gi.require_version("Gdk", "4.0")
gi.require_version("Gio", "2.0")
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


def main():
    parser = argparse.ArgumentParser(description="Live animated-SVG wallpaper for niri.")
    parser.add_argument("--svg", help="Path to the animated SVG. "
                                      "Defaults to $WL_SVG_BG_SVG.")
    parser.add_argument("--self-check", action="store_true",
                        help="Run internal assertions and exit.")
    args = parser.parse_args()

    if args.self_check:
        _self_check()
        return

    # The env fallback lets a transient unit carry the path in EnvironmentFile
    # instead of on the command line, which is what keeps a wallpaper under
    # ~/Pictures/My Wallpapers/ from being word-split into oblivion.
    svg = args.svg or os.environ.get("WL_SVG_BG_SVG", "")
    if not svg:
        parser.error("--svg is required (or set WL_SVG_BG_SVG)")

    svg_path = os.path.abspath(svg)
    if not os.path.isfile(svg_path):
        print(f"bgsvg-wallpaper: SVG not found: {svg_path}", file=sys.stderr)
        raise SystemExit(1)

    app = Gtk.Application(application_id="org.bgsvg.Wallpaper",
                          flags=Gio.ApplicationFlags.NON_UNIQUE)
    app.connect("activate", _on_activate, svg_path)
    app.run(None)


if __name__ == "__main__":
    main()
