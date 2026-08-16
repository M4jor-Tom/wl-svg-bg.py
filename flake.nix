{
  description = "wl-svg-bg — display an SVG on the Wayland background layer (wlr layer-shell)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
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
              modules = [
                { options.systemd = pkgs.lib.mkOption { type = pkgs.lib.types.attrs; default = { }; }; }
                {
                  options.wayland.systemd.target =
                    pkgs.lib.mkOption { type = pkgs.lib.types.str; default = "graphical-session.target"; };
                }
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
            }
            ''
              echo "ExecStart=$execStart"
              echo "Install=$install"
              case "$execStart" in
                *--svg*) ;;
                *) echo "ExecStart is missing --svg"; exit 1 ;;
              esac
              case "$install" in
                *graphical-session.target*) ;;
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
              modules = [
                { options.systemd = pkgs.lib.mkOption { type = pkgs.lib.types.attrs; default = { }; }; }
                {
                  options.wayland.systemd.target =
                    pkgs.lib.mkOption { type = pkgs.lib.types.str; default = "graphical-session.target"; };
                }
                # Stands in for noctalia's own home-manager module. attrsOf-anything
                # (not plain attrs, cf. the systemd stub above) because this module
                # nests an `mkIf` below this option's prefix (settings.plugins) and
                # only attrsOf-anything's merge discharges mkIf wrappers found deeper
                # than the option's own leaf.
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
            unit = evaluated.config.systemd.user.services.wl-svg-bg;
          in
          pkgs.runCommand "check-noctalia-module"
            {
              enabled = builtins.toJSON plugins.enabled;
              sources = builtins.toJSON (map (s: s.name) plugins.sources);
              install = builtins.toJSON (unit.Install or { });
            }
            ''
              echo "enabled=$enabled"
              echo "sources=$sources"
              echo "install=$install"
              case "$enabled" in
                *theta/wl-svg-bg*) ;;
                *) echo "plugin id not enabled"; exit 1 ;;
              esac
              for want in official community wl-svg-bg; do
                case "$sources" in
                  *"$want"*) ;;
                  *) echo "plugin source '$want' missing"; exit 1 ;;
                esac
              done
              case "$install" in
                *WantedBy*) echo "Install.WantedBy must be absent when the plugin owns the lifecycle"; exit 1 ;;
                *) ;;
              esac
              touch $out
            '';
      });
    };
}
