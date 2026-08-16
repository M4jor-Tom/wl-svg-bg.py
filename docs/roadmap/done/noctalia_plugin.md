# Planned: make `wl-svg-bg` a noctalia plugin

**Status:** planned — handoff for a fresh agent.

> **Superseded.** All four open questions are resolved in
> `docs/superpowers/specs/2026-08-16-noctalia-plugin-design.md`, which is the
> authoritative design. Two claims below are wrong and kept only for history:
> `plugin_api = 3` (17 is required), and the assumption that plugins cannot
> supervise a process (`runStream` can — it was rejected on trade-offs, not
> capability).

**Written:** 2026-08-16, from a session that read noctalia's source directly.
**Goal:** integrate `wl-svg-bg` with the noctalia shell *cleanly* — no two-surface conflict, no inert wallpaper UI — by using noctalia's built-in **external-wallpaper takeover** mechanism, packaged as a noctalia **plugin**.

---

## TL;DR / the decision (do not re-litigate)

- **Plugin — YES. Core PR embedding WebKit — NO.**
- noctalia's wallpaper renderer is a deliberately lean **C++/GL image compositor** (sources are `Image` and `Color` only). It exposes `setOutputExternallyManaged(connector, managed)` **precisely so external renderers (mpvpaper, and us) stay out of core** and "show through." Embedding a web engine as a new wallpaper source would fight the project's design and be rejected.
- `wl-svg-bg` **stays** an external WebKit + `gtk4-layer-shell` process. WebKit is required to run the SVG's CSS animation live — it cannot live inside noctalia's GL core, nor inside a sandboxed Luau plugin. So "the plugin" is a **thin coordination shim**, not a rewrite of the renderer.
- The plugin's job: tell noctalia to **tear down its own Background surface on the outputs `wl-svg-bg` owns**, so there is exactly one wallpaper drawer and noctalia's UI knows those outputs are externally managed. This replaces the current crude global disable (see "Current state").

## Why this matters (the problem being solved)

Today `wl-svg-bg` is wired via interlock's `animatedWallpaper` option, which spawns it **and** globally force-disables noctalia's wallpaper:
`programs.noctalia.settings.wallpaper.enabled = lib.mkForce false` (see `/home/Interlock/modules/pc/animated-wallpaper.nix`).

Two problems with that:
1. **Conflict if both run:** noctalia's wallpaper and `wl-svg-bg` both draw a `wlr-layer-shell` **Background** surface. Stacking is by map/commit order → a boot-to-boot race; the loser is hidden but still fully rendered (wasted GPU/CPU).
2. **Inert UI wart:** the global disable leaves noctalia's wallpaper *controls* (Settings → Wallpaper, launcher `wall` provider) present but silently non-functional.

The per-output external-managed handoff fixes both: noctalia yields *only* the outputs `wl-svg-bg` owns, knows they're external, and its wallpaper UI stays coherent.

## noctalia architecture — verified facts (with source refs)

- **Repo / pin:** `github:noctalia-dev/noctalia`, pinned in interlock's `flake.nix` to rev `eaa207e7d62d8a57458d2caece7c86b994ebf153` (noctalia **5.0.0**). It is a **C++/GL** Wayland shell (meson), with a **vendored Luau** plugin runtime.
- **Get the source (path is GC-ephemeral — re-derive):**
  ```sh
  nix eval --raw --impure --expr \
    '(builtins.getFlake "git+file:///home/Interlock").inputs.noctalia.outPath'
  ```

### Wallpaper subsystem
- `src/render/core/wallpaper_types.h` — `enum class WallpaperSourceKind { Image, Color }`. Static textures + shader cross-fade transitions (wipe/disc/stripes/honeycomb/pixelate) + fill modes + per-monitor + automation (rotation) + dark/light dirs. **No video / web / live source.**
- `src/shell/wallpaper/wallpaper.cpp` — draws on `LayerShellLayer::Background`, one instance per output. IPC handlers registered (`registerIpc`, ~line 737+): `wallpaper-random`, `wallpaper-next`, `wallpaper-previous`, `wallpaper-get`, `wallpaper-set`.
- **THE key mechanism** — `src/shell/wallpaper/wallpaper.h`:
  ```cpp
  // Mark an output as driven by an external wallpaper source (e.g. an mpvpaper
  // plugin): its Background surface is torn down so the external surface shows
  // through. Runtime-only (not persisted) — it clears on restart and is
  // re-asserted by the owner.
  void setOutputExternallyManaged(const std::string& connector, bool managed);
  ```
  `wallpaper.cpp` (~905–950) acts on it: `m_externallyManagedOutputs`, logs `"skipping {output} — managed by external source"` and removes its instance for those outputs.
- `src/app/application_services.cpp`: *"Let a plugin (e.g. mpvpaper) take over an output's wallpaper surface."* — confirms this is the plugin-facing path.

### Plugin system (Luau)
- `src/scripting/` — vendored **Luau** runtime. Plugins = Luau scripts + a **`plugin.toml`** manifest, **`plugin_api = 3`**.
- Entry kinds (`src/scripting/plugin_manifest.h`): **Widget**, **LauncherProvider**, **Panel**, **Service**. Entry files are **`.luau`**.
- **In-repo template (use this):** `tests/config_validate/plugin-source/wallhaven/plugin.toml` — notably itself a *wallpaper* plugin:
  ```toml
  id = "noctalia/wallhaven"
  name = "Wallhaven"
  plugin_api = 3

  [[panel]]
  id = "browser"
  entry = "panel.luau"
  width = 920
  height = 780
  placement = "attached"
  position = "auto"
  ```
- Plugin API surface: `src/scripting/script_api_context.h`, `src/scripting/luau_host.cpp` — outputs list, a wallpaper **set(path)** hook, a per-output wallpaper **enable/toggle** hook (this is the takeover), HTTP client, clipboard, state store, settings, open-settings, key handling. Sandboxed (`ui.*` prelude in `ui_prelude.h`).
- **How plugins are enabled:** noctalia setting `plugins.enabled = ["author/id", ...]` (interlock already sets `programs.noctalia.settings.plugins.enabled`). Materialization/cloning: `src/scripting/plugin_manager.cpp` (`materializeEnabled`, `cloneFirst`).
- ⚠️ **Do NOT model on `~/.config/noctalia/plugins/*`** (translator, screen-recorder, …). Those use the **old QML + `manifest.json`** format and are incompatible with v5.0.0. Use the Luau/`plugin.toml` format from the pinned source.

## Open questions the fresh agent MUST resolve first

My source greps were passed through a token compressor that mangled some identifiers (repeated words → `in`), so **read the real files** for exact names.

1. **Exact Luau API bindings** for the external-managed toggle and wallpaper-set. Read `src/scripting/luau_host.cpp` (the `luaL_Reg`/registration table — functions around `setEnabled` / `setWallpaper` / `wallpaperDirectory`) and `script_api_context.h` to get the real names and namespace (likely `noctalia.wallpaper.*`). This binding is what the plugin calls to make noctalia yield an output.
2. **Can a Luau plugin spawn/supervise a long-running process?** I found gesture/launcher `exec` actions but no plugin-service process supervisor. If **no** → keep `wl-svg-bg` spawned by the session (niri `spawn-at-startup` or a systemd user service) and let the plugin only do the takeover + settings. If **yes** → the plugin can own `wl-svg-bg`'s lifecycle.
3. **Connector ↔ monitor mapping.** `wl-svg-bg` currently draws on *all* monitors (`Gdk.Display.get_default().get_monitors()`). The plugin must mark the matching noctalia **connectors** externally-managed. Reconcile noctalia's `outputs()`/connector names with GDK's monitor connectors.
4. **Packaging/distribution.** How the plugin dir is delivered (local path vs a repo noctalia clones) and how to wire it declaratively from interlock (`plugins.enabled += ["<author>/wl-svg-bg"]`).

## Recommended plan

1. **Read:** this doc → the noctalia source files above (re-derive the path) → `wl-svg-bg/wallpaper.py`, `CLAUDE.md`, `docs/superpowers/specs/*`, `docs/superpowers/plans/*` → the `wallhaven` template → `CONTRIBUTING.md` and https://noctalia.dev/ethos.
2. **Resolve the 4 open questions** (above).
3. **Design the plugin** — id `<author>/wl-svg-bg` (or `animated-svg-wallpaper`), `plugin_api = 3`. A **Service** entry (+ optional **Panel/Settings** for choosing the SVG). On activate and on output-change: for each target output, call the external-managed takeover so noctalia tears down its surface; on deactivate/reload, release it.
4. **Decide `wl-svg-bg` lifecycle** per open question 2 (plugin-spawned if possible, else session-spawned + plugin-does-handoff).
5. **Rework interlock** (`animated-wallpaper.nix`): drop the global `wallpaper.enabled = mkForce false`; instead enable the plugin via `programs.noctalia.settings.plugins.enabled` (+ spawn `wl-svg-bg` if not plugin-spawned). This removes the inert-UI wart. Keep it opt-in/default-off, matching interlock conventions (see the memory note "prefer-interlock-module-options").
6. **Test on host Tau (niri):** enable → rebuild → relogin. Verify: one `wl-svg-bg` per monitor; noctalia yields those outputs (log `skipping {output} — managed by external source`); no two-surface race; noctalia's wallpaper UI reflects external management.
7. **Upstream (optional):** publish as *the animated-SVG wallpaper plugin*. If open question 2 is "no" (plugins can't supervise processes), the **right** core PR is to let a wallpaper plugin *declare + supervise an external wallpaper command* (generalizing the mpvpaper pattern) — **not** a WebKit wallpaper source.

## Hard constraints to preserve

- **The `LD_PRELOAD` fix must survive any refactor.** `wl-svg-bg` needs `LD_PRELOAD=…/libgtk4-layer-shell.so` (in `flake.nix` `preFixup`) or it opens as a normal window instead of a layer surface. See `wl-svg-bg/CLAUDE.md`.
- `wl-svg-bg` stays renderer-agnostic about *which* SVG; the plugin/settings choose the file. Don't couple it to `svg_builder`.

## References

- **noctalia** `github:noctalia-dev/noctalia @ eaa207e…` (v5.0.0). Source via the `nix eval` command above.
  Key files: `src/render/core/wallpaper_types.h`; `src/shell/wallpaper/wallpaper.{h,cpp}`; `src/app/application_services.cpp`; `src/scripting/{luau_host.cpp,script_api_context.h,plugin_manifest.h,plugin_manager.cpp}`; `tests/config_validate/plugin-source/wallhaven/`; `CONTRIBUTING.md`; https://noctalia.dev/ethos.
- **wl-svg-bg** — this repo: `wallpaper.py`, `flake.nix`, `CLAUDE.md`, `docs/superpowers/{specs,plans}`.
- **interlock wiring** — `/home/Interlock/modules/pc/animated-wallpaper.nix` (current) and `noctalia.nix`.
- **Design rationale** — the "conflict / good way to handle it" analysis that led here is in this repo's history and the session that produced this doc.
