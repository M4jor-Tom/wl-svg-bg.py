{
  description = "wl-svg-bg — display an SVG on the Wayland background layer (wlr layer-shell)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # Options a real home-manager module set provides and the hand-rolled
      # evalModules calls in `checks` would otherwise lack. Note `systemd` is
      # plain attrs, not attrsOf-anything — cf. the noctalia stub inline below,
      # which needs the looser type for a different reason.
      checkStubs = pkgs: [
        {
          options.systemd = pkgs.lib.mkOption {
            type = pkgs.lib.types.attrs;
            default = { };
          };
        }
        {
          options.wayland.systemd.target = pkgs.lib.mkOption {
            type = pkgs.lib.types.str;
            default = "graphical-session.target";
          };
        }
        {
          options.assertions = pkgs.lib.mkOption {
            type = pkgs.lib.types.listOf pkgs.lib.types.unspecified;
            default = [ ];
          };
        }
      ];
    in
    {
      packages = forAll (
        pkgs:
        let
          wl-svg-bg = pkgs.rustPlatform.buildRustPackage {
            pname = "wl-svg-bg";
            inherit ((pkgs.lib.importTOML ./Cargo.toml).package) version;
            # Only the crate, so editing a doc or the plugin does not rebuild
            # the renderer.
            src = pkgs.lib.fileset.toSource {
              root = ./.;
              fileset = pkgs.lib.fileset.unions [
                ./Cargo.toml
                ./Cargo.lock
                ./src
                ./tests
              ];
            };
            cargoLock = {
              lockFile = ./Cargo.lock;
              outputHashes = {
                "wallpaper-studio-ui-0.2.0" = "sha256-wwT70V2439IbSRBfjh/kkNmpZC3jOpmcaK71kQJxXNE=";
                "bgsvg-0.1.0" = "sha256-BSB1EIAeUS/JGuE3NvfbtwSf43C+SNrdKHgz5Adm/TY=";
              };
            };
            nativeBuildInputs = [
              pkgs.pkg-config
              pkgs.protobuf
              pkgs.wrapGAppsHook4
            ];
            buildInputs = [
              pkgs.gtk4
              pkgs.webkitgtk_6_0
              pkgs.gtk4-layer-shell
            ];
            # The tripwire for the floating-window bug. gtk4-layer-shell
            # interposes libwayland-client's symbols, so the loader must reach
            # it first; if it does not, GTK silently opens a normal toplevel.
            # This lists the load order the way `ldd` does and fails the build
            # on the wrong one, which is the check upstream's linking guide
            # prescribes. It runs in postInstall because the binary is still
            # the ELF there: fixup then replaces it with a wrapper that links
            # none of this.
            postInstall = ''
              LD_TRACE_LOADED_OBJECTS=1 $out/bin/wl-svg-bg | awk '
                /libgtk4-layer-shell/ { shim = NR }
                /libwayland-client/ { wayland = NR }
                END { exit !(shim && wayland && shim < wayland) }
              ' || {
                echo "libgtk4-layer-shell must load before libwayland-client"
                exit 1
              }
            '';
            # The wrapped binary starts at all; `--version` needs no display.
            doInstallCheck = true;
            nativeInstallCheckInputs = [ pkgs.versionCheckHook ];
            meta.mainProgram = "wl-svg-bg";
          };
          noctalia-plugin = pkgs.runCommand "wl-svg-bg-noctalia-plugin" { } ''
            mkdir -p $out
            cp -r ${./noctalia-plugin/wl-svg-bg} $out/wl-svg-bg
          '';
        in
        {
          inherit wl-svg-bg noctalia-plugin;
          default = wl-svg-bg;
        }
      );

      homeModules = {
        default = import ./home-module.nix { inherit self; };
        noctalia = import ./noctalia-module.nix { inherit self; };
      };

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          inputsFrom = [ self.packages.${pkgs.stdenv.hostPlatform.system}.wl-svg-bg ];
          # Everything .githooks/ runs. A tool missing here is a hook that fails.
          packages = [
            pkgs.clippy
            pkgs.rustfmt
            pkgs.cargo-deny
            pkgs.taplo
            pkgs.typos
            pkgs.nixfmt
            pkgs.statix
            pkgs.deadnix
            pkgs.stylua
            pkgs.selene
            pkgs.lua5_1
            pkgs.shellcheck
            pkgs.actionlint
            pkgs.jq
            pkgs.libxml2
            pkgs.file
          ];
          # The hooks re-enter this shell unless they find this set.
          env.WL_SVG_BG_DEVSHELL = "1";
          # Entering the shell once is what installs the hooks. Guarded,
          # because `nix develop <this flake>` can be run from another
          # repository, whose hooks this would otherwise point at nothing.
          shellHook = ''
            if [ -e .githooks/pre-push ]; then
              git config core.hooksPath .githooks || true
            fi
          '';
        };
      });

      checks = forAll (pkgs: {
        # `nix flake check` only evaluates `packages`; this makes it build the
        # renderer, which is where its tests and the link-order tripwire run.
        package = self.packages.${pkgs.stdenv.hostPlatform.system}.wl-svg-bg;

        # The unit module alone, with noctalia nowhere in sight.
        home-module =
          let
            evaluated = pkgs.lib.evalModules {
              modules = checkStubs pkgs ++ [
                (import ./home-module.nix { inherit self; })
                {
                  programs.wl-svg-bg = {
                    enable = true;
                    svg = "/tmp/wall.svg";
                  };
                }
              ];
              # `lib` is passed explicitly: plain `lib.evalModules` does not
              # inject it the way NixOS's own evalModules call does.
              specialArgs = {
                inherit pkgs;
                inherit (pkgs) lib;
              };
            };
            unit = evaluated.config.systemd.user.services.wl-svg-bg;
          in
          pkgs.runCommand "check-home-module"
            {
              execStart = unit.Service.ExecStart;
              install = builtins.toJSON (unit.Install or { });
              # These two are a cross-component contract with the already-shipped
              # noctalia-plugin/wl-svg-bg/service.luau, which writes
              # ~/.local/state/wl-svg-bg/env containing WL_SVG_BG_SVG=<path>.
              # Nothing else guards them, and a silent drift here means the
              # settings picker appears to work while changing nothing.
              envFile = unit.Service.EnvironmentFile;
              environment = builtins.toJSON unit.Service.Environment;
            }
            ''
              echo "ExecStart=$execStart"
              echo "Install=$install"
              echo "EnvironmentFile=$envFile"
              echo "Environment=$environment"
              case "$execStart" in
                *--svg*) ;;
                *) echo "ExecStart is missing --svg"; exit 1 ;;
              esac
              case "$execStart" in
                *"\''${WL_SVG_BG_SVG}"*) ;;
                *) echo "ExecStart must expand \''${WL_SVG_BG_SVG}"; exit 1 ;;
              esac
              [ "$envFile" = "-%h/.local/state/wl-svg-bg/env" ] || {
                echo "EnvironmentFile must match the path service.luau writes"; exit 1; }
              case "$environment" in
                *WL_SVG_BG_SVG=*) ;;
                *) echo "Environment must seed WL_SVG_BG_SVG as the fallback"; exit 1 ;;
              esac
              case "$install" in
                *WantedBy*graphical-session.target*) ;;
                *) echo "Install.WantedBy must be present without the noctalia module"; exit 1 ;;
              esac
              touch $out
            '';

        # The noctalia module: registers the plugin AND suppresses Install.
        # This is the path that previously hit infinite recursion, so this check
        # exists specifically so that regression cannot return silently.
        noctalia-module =
          let
            evaluated = pkgs.lib.evalModules {
              modules = checkStubs pkgs ++ [
                # Stands in for noctalia's own home-manager module. attrsOf-anything
                # (not plain attrs, cf. the systemd stub above) because this module
                # nests an `mkIf` below this option's prefix (settings.plugins) and
                # only attrsOf-anything's merge discharges mkIf wrappers found deeper
                # than the option's own leaf. Note: this stub is more permissive than
                # noctalia's real `oneOf [ tomlFormat.type str path ]` for `source`,
                # which is why it cannot catch the key-name defect below — that
                # coverage gap is known and out of scope here.
                {
                  options.programs.noctalia = pkgs.lib.mkOption {
                    type = pkgs.lib.types.attrsOf pkgs.lib.types.anything;
                    default = { };
                  };
                }
                (import ./noctalia-module.nix { inherit self; })
                {
                  programs.wl-svg-bg = {
                    enable = true;
                    svg = "/tmp/wall.svg";
                  };
                }
              ];
              specialArgs = {
                inherit pkgs;
                inherit (pkgs) lib;
              };
            };
            plugins = evaluated.config.programs.noctalia.settings.plugins;
            # `plugin_settings` is where the `svg` seed (finding 1) lives:
            # without it, the plugin's empty `default = ""` means the unit
            # never starts on first boot. Assert it landed, not just that the
            # module evaluated.
            seededSvg = evaluated.config.programs.noctalia.settings.plugin_settings."theta/wl-svg-bg".svg or "";
            unit = evaluated.config.systemd.user.services.wl-svg-bg;
          in
          pkgs.runCommand "check-noctalia-module"
            {
              enabled = builtins.toJSON plugins.enabled;
              # Serialise the WHOLE source list, not just names: `location` is the
              # only reason a kind="path" source exists, and mapping to names left
              # it unevaluated so the plugin derivation was never even built.
              source = builtins.toJSON plugins.source;
              install = builtins.toJSON (unit.Install or { });
              inherit seededSvg;
              # A positive assertion, so this check cannot pass merely because
              # `unit` was malformed and `Install or {}` fell through to default.
              execStart = unit.Service.ExecStart;
            }
            ''
              echo "enabled=$enabled"
              echo "source=$source"
              echo "install=$install"
              echo "seededSvg=$seededSvg"
              [ -n "$seededSvg" ] || {
                echo "plugin_settings.\"theta/wl-svg-bg\".svg must be seeded and non-empty"; exit 1; }
              case "$enabled" in
                *theta/wl-svg-bg*) ;;
                *) echo "plugin id not enabled"; exit 1 ;;
              esac
              for want in official community wl-svg-bg; do
                case "$source" in
                  *"\"$want\""*) ;;
                  *) echo "plugin source '$want' missing"; exit 1 ;;
                esac
              done
              case "$source" in
                *wl-svg-bg-noctalia-plugin*) ;;
                *) echo "path source location does not point at the plugin derivation"; exit 1 ;;
              esac
              case "$install" in
                *WantedBy*) echo "Install.WantedBy must be absent when the plugin owns the lifecycle"; exit 1 ;;
                *) ;;
              esac
              case "$execStart" in
                *--svg*) ;;
                *) echo "unit is malformed: ExecStart missing --svg"; exit 1 ;;
              esac
              touch $out
            '';

        # The default path once the plugin owns the SVG: nothing pinned in Nix,
        # so the settings picker is the only source of truth. The old design
        # could not express this — `svg` was mandatory, so reaching the picker
        # meant declaring the very thing the picker sets.
        noctalia-module-no-svg =
          let
            evaluated = pkgs.lib.evalModules {
              modules = checkStubs pkgs ++ [
                {
                  options.programs.noctalia = pkgs.lib.mkOption {
                    type = pkgs.lib.types.attrsOf pkgs.lib.types.anything;
                    default = { };
                  };
                }
                (import ./noctalia-module.nix { inherit self; })
                { programs.wl-svg-bg.enable = true; }
              ];
              specialArgs = {
                inherit pkgs;
                inherit (pkgs) lib;
              };
            };
            # The home-module guard, exercised on the one configuration it exists
            # to reject: no plugin to supply an SVG, and none pinned either.
            unguarded = pkgs.lib.evalModules {
              modules = checkStubs pkgs ++ [
                (import ./home-module.nix { inherit self; })
                { programs.wl-svg-bg.enable = true; }
              ];
              specialArgs = {
                inherit pkgs;
                inherit (pkgs) lib;
              };
            };
            unit = evaluated.config.systemd.user.services.wl-svg-bg;
          in
          pkgs.runCommand "check-noctalia-module-no-svg"
            {
              pluginSettings = builtins.toJSON (
                evaluated.config.programs.noctalia.settings.plugin_settings or { }
              );
              environment = builtins.toJSON (unit.Service.Environment or [ ]);
              install = builtins.toJSON (unit.Install or { });
              enabled = builtins.toJSON evaluated.config.programs.noctalia.settings.plugins.enabled;
              execStart = unit.Service.ExecStart;
              guardFires = builtins.toJSON (builtins.any (a: !a.assertion) unguarded.config.assertions);
            }
            ''
              echo "pluginSettings=$pluginSettings"
              echo "environment=$environment"
              echo "install=$install"
              echo "guardFires=$guardFires"
              case "$pluginSettings" in
                *theta/wl-svg-bg*)
                  echo "nothing was pinned, so nothing may be seeded — a seed here fights the picker"; exit 1 ;;
                *) ;;
              esac
              [ "$environment" = "[]" ] || {
                echo "Environment must be empty without a pinned SVG; got $environment"; exit 1; }
              case "$install" in
                *WantedBy*) echo "Install.WantedBy must be absent when the plugin owns the lifecycle"; exit 1 ;;
                *) ;;
              esac
              case "$enabled" in
                *theta/wl-svg-bg*) ;;
                *) echo "plugin id must still be enabled without a pinned SVG"; exit 1 ;;
              esac
              case "$execStart" in
                *--svg*) ;;
                *) echo "unit is malformed: ExecStart missing --svg"; exit 1 ;;
              esac
              [ "$guardFires" = "true" ] || {
                echo "home-module must assert when enabled with no SVG and no plugin"; exit 1; }
              touch $out
            '';
      });
    };
}
