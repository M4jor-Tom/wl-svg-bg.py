# Design: the renderer in Rust

**Date:** 2026-12-06
**Status:** approved design
**Supersedes:** the load-order and packaging sections of `CLAUDE.md` as they
stood for `wallpaper.py`.

## Goal

Replace `wallpaper.py` with a Rust crate that behaves the same, and put every
file in the repository behind an automated gate that runs in a git hook and
again, verbatim, in CI.

## Hard constraints

1. **The contract with the plugin and the unit does not move.** Binary name
   `wl-svg-bg`, `--svg <path>`, and the `$WL_SVG_BG_SVG` fallback are what
   `service.luau`, `home-module.nix` and `noctalia-module.nix` depend on. None
   of those three files changes behaviour.
2. **The surface is the same surface.** One `ApplicationWindow` per monitor,
   BACKGROUND layer, four edges anchored, `exclusive_zone = -1`, keyboard
   `NONE`, application id `org.bgsvg.Wallpaper`, the layer-shell namespace left
   at its default. A user's compositor layer rules keep matching.
3. **The renderer stays noctalia-agnostic.**
4. **The wallpaper must never open as a floating window.** The mechanism that
   guarantees this changes (below); the guarantee does not.

## Scope

In: `wallpaper.py` → a Rust crate; the flake's package and a dev shell; lint
configuration; two git hooks; a CI workflow; the docs that describe any of it.

Out: the Luau plugin's logic, the two home-manager modules' logic, renaming the
GitHub repository (`wl-svg-bg.py`), a commit-msg hook.

## Crate

```
Cargo.toml      deps: gtk4 0.11, webkit6 0.6, gtk4-layer-shell 0.9, clap 4; [lints]
clippy.toml     complexity caps
deny.toml       cargo-deny policy
src/main.rs     the CLI as a clap-derive struct; builds and runs the Application
src/plan.rs     pure — monitors that exist vs surfaces held → what to add and drop
src/page.rs     pure — SVG path → the HTML wrapper document
src/surface.rs  the GTK shell — builds one surface, applies the plan on hotplug
```

One binary crate, no `lib.rs`, no workspace, no traits: there is one
implementation of everything. `plan` and `page` are the functional core and
hold the unit tests; `surface` is the imperative shell and is verified live.

"Declarative" here is a style, applied where the language offers it:

| Concern | Imperative in Python | Declarative in Rust |
|---|---|---|
| CLI and env fallback | `args.svg or os.environ.get(…)`, manual `isfile` | `#[arg(long, env = "WL_SVG_BG_SVG", value_parser = …)]` |
| Widgets | setter calls | `::builder()` chains |
| Anchors | a `for` over a tuple | a `for` over an array of `Edge` |
| Hotplug | set arithmetic inline | `Plan::between(&live, &held)`, applied by `surface` |
| Lint policy | — | `[lints]` in `Cargo.toml`, thresholds in `clippy.toml` |

### Behaviour that changes on purpose

- `--self-check` is removed. It existed because a script had no test runner;
  its five assertions are `cargo test` cases now. `--version` replaces it as
  the "does the binary start anywhere" smoke test.
- An SVG that does not exist exits **2** (clap's usage error) instead of 1.
  Nothing reads the code; `Restart=on-failure` treats both alike.
- The path is percent-encoded into the wrapper's `file://` URI by
  `gio::File::uri()`, and `&` is escaped for HTML. The Python pasted the raw
  path, so a `#` or `%` in a filename silently loaded nothing.
- A relative `--svg` is made absolute **without** resolving symlinks, as
  `os.path.abspath` did: an SVG symlinked from the Nix store keeps resolving
  its relative resources next to the link.
- Crate version `0.2.0`; the flake reads it from `Cargo.toml`.

## Link order

`gtk4-layer-shell` interposes libwayland-client's symbols, so the loader has to
reach it first. Python could only arrange that at run time (`ctypes.CDLL` with
`RTLD_GLOBAL`, above the `gi` import, plus a Nix `substituteInPlace` of the
soname). A linked binary states it at build time: `libgtk4-layer-shell` is a
direct `DT_NEEDED` entry of the executable, `libwayland-client` is reached only
through `libgtk-4`, and the loader's breadth-first order puts every direct
dependency ahead of every transitive one.

The `CDLL` call, `RTLD_GLOBAL`, and the soname substitution are all deleted.
Still one mechanism; it is now the linker's.

**Tripwire.** `--replace-fail` used to be what failed the build when the
mechanism drifted. Its replacement is a `postInstall` step that lists the
binary's load order and fails unless `libgtk4-layer-shell` precedes
`libwayland-client` — the check the upstream linking guide prescribes, run on
every build.

**Proof, first task.** Build it, read the load order, then run it in a live
niri session and confirm no `Failed to initialize layer surface` on stderr and
a Background-layer surface per output. If the order is wrong, a `build.rs`
emitting `cargo:rustc-link-lib=gtk4-layer-shell` puts it first on the link line.

## Quality gates

Lints: clippy `all`, `pedantic`, `nursery`, plus `unwrap_used`, `expect_used`,
`panic`, `dbg_macro`, `todo`; warnings are errors in the hook.
`unsafe_code = "forbid"`.

Caps: cognitive complexity 10, 40 lines per function, 4 arguments, nesting 3,
200 lines per `.rs` file (a one-line check — clippy has no file-length lint).

Every tracked file type has a gate:

| Files | Gate |
|---|---|
| `*.rs` | rustfmt, clippy, the caps, `cargo test` |
| `Cargo.lock` | `--locked`, `cargo deny` (advisories, licences, sources) |
| `*.toml` | taplo |
| `*.nix`, `flake.lock` | nixfmt, statix, deadnix, `nix flake check` |
| `*.luau`, `*.lua` | stylua, selene, `tests/test_service.lua` |
| `*.json` | `jq empty` |
| `*.svg` | `xmllint --noout` |
| `thumbnail.webp` | dimensions are 960×540, the store's requirement |
| hooks, workflow | shellcheck, actionlint |
| everything, docs included | typos |

### Hooks

Two plain scripts under `.githooks/`, selected by `core.hooksPath`. No hook
framework: cargo is not installed globally on the development machine, so any
framework would need a wrapper that enters the dev shell, and at that point the
wrapper is the hook.

- Each script re-executes itself under `nix develop` unless the dev shell's
  marker variable is set, so it works from any shell and cannot be skipped by a
  missing tool.
- `pre-commit` — formatters in check mode, clippy, the caps, every linter in
  the table. Seconds, incremental.
- `pre-push` — runs `pre-commit`, then `cargo test`, the Lua test,
  `cargo deny check`, `nix flake check`. The flake check builds the package,
  which is where the link-order tripwire runs.
- `pre-commit` reads the working tree, not the index. A partially staged commit
  can pass on the strength of an unstaged fix; CI, on a clean checkout, is what
  catches that.

### CI

GitHub Actions, on every push: check out, install Nix, run `.githooks/pre-push`. The workflow
contains no check of its own, so the hooks and CI cannot disagree.

## Packaging

`rustPlatform.buildRustPackage` with `cargoLock.lockFile`, `pkg-config` and
`wrapGAppsHook4` as native inputs, `gtk4`, `webkitgtk_6_0`, `gtk4-layer-shell`
as inputs. Python, PyGObject and gobject-introspection leave the closure. The
source is a `fileset` of the crate's files only, so editing a doc or the plugin
does not rebuild the renderer. `checks.package` makes `nix flake check` build
it. `devShells.default` takes its inputs from the package and adds the tools in
the table above.

No crane, no rust-overlay: the toolchain is the one `flake.lock` already pins.
Dependencies rebuild whenever the crate's sources change; add crane when that
build time starts to hurt.

## Testing

- `plan` — the five `_self_check` cases.
- `page` — spaces, `#` and `&` in a path; the `object-fit: cover` rule.
- CLI — the definition is well-formed; `--svg` is required and bound to
  `WL_SVG_BG_SVG` (read from the definition: setting the environment in a test
  is `unsafe` in edition 2024, and the crate forbids `unsafe`); a missing path
  and a directory are rejected; a relative path comes back absolute.
- `surface` — live, as under "Proof" above.

## Order of work

1. Scaffold the crate and the dev shell; prove the link order live.
2. Port `plan`, `page`, the CLI — test first — then `surface`.
3. Package it, add the tripwire, delete `wallpaper.py`.
4. Gates: configs, the two hooks, CI. The reformatting nixfmt and stylua impose
   on existing files goes in its own commit.
5. Rewrite the affected `CLAUDE.md` sections and the plugin README's
   dependency line.
