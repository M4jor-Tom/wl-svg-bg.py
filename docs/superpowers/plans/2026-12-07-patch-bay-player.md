# Patch Bay player implementation plan

> **For agentic workers:** Use `superpowers:executing-plans` for inline execution or `superpowers:subagent-driven-development` for delegated execution. Check off the steps as they pass.

**Goal:** Play a saved Patch Bay project with `wl-svg-bg --project PATH` after the editor has exited.

**Architecture:** Load one immutable project before GTK starts. One sampler resolves it for the process. Render a changed scene once and deliver the latest successful SVG to each ready WebView. Keep ordinary SVG files on the existing `<img>` path.

**Tech stack:** Rust, `bgsvg`, clap, GLib/GTK4, WebKitGTK, layer-shell, Nix.

**Spec:** [Play a saved Patch Bay project](../specs/2026-12-07-patch-bay-player-design.md).

## Global constraints

- Version 1 `active.json`, read once per launch, at most 1 MiB. Preserve existing project validation, Design fallback and inactive-route behavior. No watcher or intermediate files.
- Sample once a second with cables, never without. No WebKit reload for a speed-only change. No changes to the generator schema, Noctalia or Home Manager.
- `--svg` and `WL_SVG_BG_SVG` keep working. An explicit project overrides the environment, but conflicts with an explicit `--svg`.
- Paths below are relative to the player unless prefixed with `UI/`, meaning the sibling `wallpaper.studio.ui` checkout. Run build and Git commands from the owning repository. Keep both repos' existing checks.

## 1. Share the project reader, sampler and frame calculation

**Files:** `UI/Cargo.toml`, `UI/Cargo.lock`, `UI/src/{lib,frame,main,project,page,cfg}.rs`; reuse `bindings.rs`, `signals.rs`, `effects.rs`, `schema.rs` and `assets/playback.js` in place.

- [ ] Add a library integration test in `UI/tests/project_playback.rs`. Start with this project and assert the behavior below. Run `cargo test --test project_playback` in the UI development shell; first failure should be the missing library API.

  ```json
  {"version":1,"design":{"icon":{"punk":{"rider":{"spin_rpm":9}}}},"size":[640,360],"cables":{"icon.punk.rider.spin_rpm":{"source":"cpu","map":{"kind":"range","out":[6,12]}}}}
  ```

  ```rust
  let mut frames = Frames::new(load_project(&path)?);
  let cpu = |pct| Samples { cpu: pct, ..Samples::default() };
  let design = frames.step(&cpu(None))?.unwrap();
  let slow = frames.step(&cpu(Some(0.0)))?.unwrap();
  assert_ne!(slow, design);
  assert!(frames.step(&cpu(Some(1.0)))?.is_none()); // still 6 RPM
  let fast = frames.step(&cpu(Some(100.0)))?.unwrap();
  assert_ne!(slow, fast);
  assert_eq!(frames.step(&cpu(None))?.as_ref(), Some(&design));
  ```

- [ ] Expose `load_project(&Path) -> io::Result<Project>`, `Sampler`, `Samples`, `Frames`, and `PLAYBACK_JS` from `UI/src/lib.rs`. Move, don't copy, the bounded reader and `MAX_BYTES` out of `project.rs`; leave form reconstruction, saving and HTTP handling in the editor. Put the existing bindings, effects, schema and sampler modules under one crate root. Import them from the binary instead of redeclaring them. Move `page.rs`'s inherent `Source::display` to an editor-local trait or function; Rust prohibits an inherent impl in the consuming crate. Expose the dotted-path reader to the editor where `project.rs` needs it. Return `PLAYBACK_JS` from the existing `/playback.js` route.
- [ ] Give the package a default `editor` feature and require it for the binary. Make editor-only dependencies optional (in particular `tiny_http`, `tempfile` for saving and `form_urlencoded` for form decoding; keep test dependencies available). Keep the resolver's selector/field helpers available to the library without the feature; gate editor-only form handling. The player depends on the library with `default-features = false` and does not run or link an HTTP server.
- [ ] In `frame.rs`, use `Frames::new(project: Project) -> Self`, `Frames::is_reactive(&self) -> bool`, and `Frames::step(&mut self, &Samples) -> Result<Option<String>, String>`. Derive `is_reactive` from `!project.cables.is_empty()`. For `step`, use `bindings::resolve`; compare `resolved.scene` to the last successfully rendered scene **before** `bgsvg::render_to_string`. The immutable project's `size` cannot change. Store the new scene only after successful render. Reference: `git show 8cb8913^:src/frames.rs` in UI has the original compare-before-render algorithm; do not restore its loop that opens the path on every tick.
- [ ] Extend the test: atomically replace `path` with a different valid project, then drive the original `frames` through both RPM endpoints again. Both outputs must still match `slow` and `fast`. Construct a new `Frames` from `path` and require the new design. Test missing file, excessive file size, unsupported version, invalid cable and no-cable `is_reactive() == false`. Run `cargo test --locked`, `cargo check --lib --locked --no-default-features`, and `nix build .#server --no-link`. Commit only the shared API/editor changes.

## 2. Select and preflight the input before creating a wallpaper surface

**Files:** `Cargo.toml`, `Cargo.lock`, `flake.nix`, `deny.toml`, `src/main.rs`, new `src/input.rs`. Consumes the library from step 1.

- [ ] Test input selection as a pure function taking the two CLI paths and a supplied fallback, not by mutating the process environment. Cases: neither and no fallback → usage error; fallback alone → SVG; explicit SVG wins; explicit project wins even over a *nonexistent* fallback; both flags → usage error. Keep existing SVG path tests. Add a child-process check with no display: an unsupported project must fail with the project-version diagnostic, not a GTK error.
- [ ] Parse explicit flags as `Option<PathBuf>` with a clap conflict and read `std::env::var_os("WL_SVG_BG_SVG")` only as fallback. Validate only the selected path. Before GTK activation, `load_project`, construct `Frames` and obtain its first SVG from `step(&Samples::default())`. Propagate the path and reason on failure. For static input keep calling `page::html` as today. For project input pass the initial SVG and frame state to the project path in step 3. Do not retain the project filename for sampling.
- [ ] Use a sibling path temporarily to develop both checkouts. For delivery, pin the shared library's actual fetchable Git revision from step 1 in the player dependency and lockfile, not a local path. Set `pkgs.protobuf` as a native build input for `bgsvg` and add Nix `cargoLock.outputHashes` for both Git sources. Include integration tests in the player's Nix fileset if placed in `tests/`. Allow only the specific new Git URLs in `deny.toml`; inspect license findings rather than disabling the gate. If upstream has no recorded license, obtain maintainer direction before release. Do not publish branches merely to make a local test pass.
- [ ] Run the pure CLI tests with `cargo test --locked`; re-run the child-process check when main is wired to the surfaces. Check `cargo tree -e normal` has one `bgsvg` and no `tiny_http`. Commit the input and packaging work with the working player path; do not ship a flag that silently displays a static first frame.

## 3. Deliver changed pictures to live monitors

**Files:** `src/{main,page,surface}.rs`, new `src/playback.rs`. Keep `src/plan.rs` unchanged.

- [ ] Test delivery bookkeeping independently of GTK: with latest revision 1 and view A loading, deliver nothing. Mark A ready → send 1. Publish 2 then 3 before 1 is acknowledged → send only 3 after completion. Add ready view B → send 3 to B without sending again to A. Remove B while a send is pending → its callback must not affect a replacement view on the same connector.
- [ ] Keep one latest `(revision, SVG)` for the process and per-project-view readiness, last applied revision and at most one outstanding call. Keep static views on their existing wrapper. Construct project pages with a full-viewport `#stage`, a covering inline SVG (preserve aspect ratio and crop, do not stretch), and `PLAYBACK_JS`. Connect WebKit's load-finished handler **before** `load_html`; a ready view always requests the latest revision. Key callbacks to the actual view or weak handle, not just its connector name. Don't hold a registry borrow across a callback.
- [ ] Pass the generated text as WebKit data, not JS source or HTML interpolation. With the locked `webkit6` crate the relevant call is:

  ```rust
  let args = glib::VariantDict::new(None);
  args.insert("svgText", svg.as_str());
  view.call_async_javascript_function(
      "return window.updateWallpaper(svgText);", Some(&args.end()),
      None, None, gio::Cancellable::NONE, on_applied,
  );
  ```

  `on_applied` verifies a true result before marking that revision displayed. Log failure without clearing the last good picture or immediately resending the same failed revision in a tight loop. Never inline an arbitrary file passed to `--svg`.
- [ ] Install one `glib::timeout_add_seconds_local(1, …)` for a reactive project, outside monitor creation. Keep one `Sampler` so counter differences survive between calls; publish only `Ok(Some(svg))`. `Ok(None)` and render errors do not disturb views. A static project still keeps the latest SVG for a monitor added later. Keep the existing application hold during zero-monitor transitions. Run `cargo test --locked` and the player's pre-commit hook in its development environment.

## 4. Prove playback, hotplug and the restart boundary

**Files:** player `src/playback.rs` tests, new `tests/project-wayland.sh`, `CLAUDE.md`; `UI/README.md`. Use the existing `UI/tests/playback.html` as the phase oracle, not as evidence that the actual player works.

- [ ] In the acceptance script, start private headless Sway (`WLR_BACKENDS=headless`, `WLR_RENDERER=pixman`) on a private session bus and temporary XDG directories. Never reuse the personal `SWAYSOCK`, Wayland display or project file. Save the RPM fixture through the real editor, stop the editor, and start the player. Drive deterministic readings in the test process (a test-only sample supplier using the production publish path); separately launch the ordinary binary to exercise its real CLI, default sampler and project preflight. Expose no debug endpoint or simulation flag in the production binary.
- [ ] In the actual project WebView capture `.zspin`, its `Animation`, duration and normalized progress immediately around a 6→12 RPM update. Require the same node and clock, duration 10000→5000 ms, no phase reset, and continued motion. Hold a steady reading, create a second output with `swaymsg create_output` on the private IPC socket, and verify it gets the latest picture without another sample change or a reload on the first display. Remove an output with the corresponding headless backend/compositor operation and verify the survivor still updates. A screenshot alone does not establish clock identity.
- [ ] Replace the saved design during playback. While readings change, require the old design to continue animating at the mapped speeds. Stop and relaunch with the same path; require the new design. Run the existing editor fixture normally and with `?control`; the replacing control must fail specifically on clock or node continuity. Use Playwright for the browser fixture and a real WebKitGTK view for the player.
- [ ] Document `wl-svg-bg --project "$HOME/.config/wallpaper.studio.ui/active.json"`, `--svg`, restart-on-save and the sensor fallback. Run `.githooks/pre-push` and `nix flake check` in the player and the UI checks in step 1. Preserve the existing layer-shell link-order check. Report headless compositor, simulated sensors, real hardware and packaging results separately. Commit the acceptance coverage and docs; no desktop service or plugin changes.
