{
  description = "wl-svg-bg — display an SVG on the Wayland background layer (wlr layer-shell)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # Options a real home-manager module set provides and the hand-rolled
      # evalModules calls in `checks` would otherwise lack. Note `systemd` is
      # plain attrs, not attrsOf-anything — cf. the noctalia stub inline below,
      # which needs the looser type for a different reason.
      checkStubs = pkgs: [
        { options.systemd = pkgs.lib.mkOption { type = pkgs.lib.types.attrs; default = { }; }; }
        {
          options.wayland.systemd.target =
            pkgs.lib.mkOption { type = pkgs.lib.types.str; default = "graphical-session.target"; };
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
          py = pkgs.python3.withPackages (ps: [ ps.pygobject3 ]);
          wl-svg-bg = pkgs.stdenv.mkDerivation {
            pname = "wl-svg-bg";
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
              install -Dm755 ${./wallpaper.py} $out/bin/wl-svg-bg
              substituteInPlace $out/bin/wl-svg-bg \
                --replace-fail '#!/usr/bin/env python3' '#!${py}/bin/python3'
              runHook postInstall
            '';
            # gtk4-layer-shell must be loaded before libwayland-client or GTK
            # falls back to a normal toplevel window instead of a layer-shell
            # surface. PyGObject imports Gtk (which pulls in libwayland) before
            # Gtk4LayerShell, so force it to load first via LD_PRELOAD.
            preFixup = ''
              gappsWrapperArgs+=(
                --prefix LD_PRELOAD : "${pkgs.gtk4-layer-shell}/lib/libgtk4-layer-shell.so"
              )
            '';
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

      checks = forAll (pkgs: {
        # The unit module alone, with noctalia nowhere in sight.
        home-module =
          let
            evaluated = pkgs.lib.evalModules {
              modules = checkStubs pkgs ++ [
                (import ./home-module.nix { inherit self; })
                { programs.wl-svg-bg = { enable = true; svg = "/tmp/wall.svg"; }; }
              ];
              # `lib` is passed explicitly: plain `lib.evalModules` does not
              # inject it the way NixOS's own evalModules call does.
              specialArgs = {
                inherit pkgs;
                lib = pkgs.lib;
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
                { options.programs.noctalia = pkgs.lib.mkOption { type = pkgs.lib.types.attrsOf pkgs.lib.types.anything; default = { }; }; }
                (import ./noctalia-module.nix { inherit self; })
                { programs.wl-svg-bg = { enable = true; svg = "/tmp/wall.svg"; }; }
              ];
              specialArgs = {
                inherit pkgs;
                lib = pkgs.lib;
              };
            };
            plugins = evaluated.config.programs.noctalia.settings.plugins;
            # `plugin_settings` is where the `svg` seed (finding 1) lives:
            # without it, the plugin's empty `default = ""` means the unit
            # never starts on first boot. Assert it landed, not just that the
            # module evaluated.
            seededSvg =
              evaluated.config.programs.noctalia.settings.plugin_settings."theta/wl-svg-bg".svg or "";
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
            common = [
              { options.programs.noctalia = pkgs.lib.mkOption { type = pkgs.lib.types.attrsOf pkgs.lib.types.anything; default = { }; }; }
              (import ./noctalia-module.nix { inherit self; })
              { programs.wl-svg-bg.enable = true; }
            ];
            evaluated = pkgs.lib.evalModules {
              modules = checkStubs pkgs ++ common;
              specialArgs = {
                inherit pkgs;
                lib = pkgs.lib;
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
                lib = pkgs.lib;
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
