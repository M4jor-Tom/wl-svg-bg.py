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

      homeModules.default = import ./home-module.nix { inherit self; };

      checks = forAll (pkgs: {
        home-module =
          let
            evaluated = pkgs.lib.evalModules {
              modules = [
                # Stubs for the home-manager options the module writes into.
                { options.systemd = pkgs.lib.mkOption { type = pkgs.lib.types.attrs; default = { }; }; }
                {
                  options.wayland.systemd.target =
                    pkgs.lib.mkOption { type = pkgs.lib.types.str; default = "graphical-session.target"; };
                }
                (import ./home-module.nix { inherit self; })
                {
                  programs.wl-svg-bg = {
                    enable = true;
                    svg = "/tmp/wall.svg";
                    noctalia = false;
                  };
                }
              ];
              # `lib` is passed explicitly: plain `lib.evalModules` does not
              # inject it the way NixOS's own evalModules call does.
              specialArgs = {
                inherit pkgs;
                lib = pkgs.lib;
              };
            };
            execStart = evaluated.config.systemd.user.services.wl-svg-bg.Service.ExecStart;
          in
          pkgs.runCommand "check-home-module" { inherit execStart; } ''
            echo "ExecStart=$execStart"
            case "$execStart" in
              *--svg*) ;;
              *) echo "ExecStart is missing --svg"; exit 1 ;;
            esac
            touch $out
          '';
      });
    };
}
