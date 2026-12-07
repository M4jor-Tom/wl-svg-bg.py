# Play a saved Patch Bay project in wl-svg-bg

`wl-svg-bg --project PATH` plays the version 1 document written by **Save project** in `wallpaper.studio.ui`. The editor can exit before the player starts. The existing `--svg PATH` mode, including its `WL_SVG_BG_SVG` fallback, continues to display arbitrary SVG files without sampling the machine. An explicit `--project` takes precedence over that environment fallback; giving both flags explicitly is an error.

## Project to picture

1. Read the selected file once at startup. Use the editor's size-limited project reader and validate the version, design, pixel dimensions and cables before opening wallpaper surfaces. A bad input exits with a diagnostic. In this first slice the selection is a snapshot: restart the player to pick up a subsequent Save. No file watcher, intermediate parameter files or editor service.
2. Share a Rust library from the editor repository for project loading, sampling and resolution. Editor preview and player use the same cable semantics (rounding, eligibility, battery overrides and fallback to the original Design). Keep forms and HTTP endpoints out of the player. The `design` is a generator configuration; the surrounding project and its sensors are not additions to `parameters.proto`.
3. Keep one sampler per process. Render a first scene even if CPU and network counters do not yet have two readings. With cables, sample once a second; without cables, render once and skip the timer. Compare the resolved scene and size to the last good result **before** rendering. On change, use `bgsvg` in-process to generate one SVG for all monitors. An invalid runtime result leaves the previous good picture visible; subsequent samples may recover. Do not write to the project file.

## Picture to monitor

Keep the current layer-shell setup and monitor diff. For `--project`, retain each WebView and wait for its inline stage to load. Deliver the latest good SVG when a view becomes ready, including after hotplug, even if the scene has not changed. A slow or newly connected display needs only the latest update, not a backlog. Adding a display must not reload existing views. Monitors show the same scene; their animation clocks need not be synchronized.

Use the editor's `assets/playback.js` updater from one shared source. Pass generated SVG as data, not executable JavaScript. Only SVG produced by `bgsvg` for a validated project enters this inline path; ordinary `--svg` files stay in the existing image wrapper. Compatible speed changes retain the animated node, clock and phase. A structural scene change may replace the tree. WebKit, not the sampler, drives the animation between updates.

## Acceptance checks

- Save a CPU-to-rider-RPM project, close the editor, and start the standalone player under nested headless Sway with temporary XDG state. Supply deterministic CPU readings. Two readings mapped to the same RPM produce no second render; a different RPM changes the duration in WebKit without replacing the spin node or resetting its normalized phase. Verify that a deliberately replacing updater fails that continuity check.
- Connect a second output while the mapped RPM is steady. Its first ready view gets the current scene; the first output keeps its animation. Disconnecting either output leaves the other running.
- Exercise missing readings (Design fallback), an invalid project at startup (error before takeover), and the unchanged SVG CLI and environment fallback. Run the existing editor and player tests and Nix packaging checks with a pinned shared-library revision.

No Noctalia or Home Manager changes in this slice. No per-property rendering shortcuts until measurements show whole-scene generation is the bottleneck.
