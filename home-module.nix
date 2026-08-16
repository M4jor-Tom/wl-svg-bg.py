# home-manager module: runs wl-svg-bg as a user service and, when noctalia is
# present, registers the plugin that makes noctalia yield the outputs it owns.
{ self }:
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.wl-svg-bg;
  plugin = self.packages.${pkgs.stdenv.hostPlatform.system}.noctalia-plugin;
in
{
  options.programs.wl-svg-bg = {
    enable = lib.mkEnableOption "the wl-svg-bg animated SVG wallpaper";

    svg = lib.mkOption {
      type = lib.types.path;
      description = ''
        The CSS-animated SVG to render. Used as the unit's fallback; when the
        noctalia plugin is active its settings picker overrides this at runtime.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.wl-svg-bg;
      defaultText = lib.literalExpression "wl-svg-bg.packages.\${system}.wl-svg-bg";
      description = "The wl-svg-bg package to run.";
    };

    noctalia = lib.mkOption {
      type = lib.types.bool;
      default = config.programs ? noctalia;
      defaultText = lib.literalExpression "config.programs ? noctalia";
      description = ''
        Register the noctalia plugin so noctalia yields the outputs wl-svg-bg
        draws on. When off, the unit is started by the graphical session
        instead of by the plugin.
      '';
    };
  };

  # The `//` must sit INSIDE mkIf. `lib.mkIf c {...}` returns the wrapper
  # `{ _type = "if"; condition = c; content = {...}; }`, so merging onto its
  # result would make `programs` a sibling of `_type` rather than part of
  # `content`, and the module system would drop it.
  config = lib.mkIf cfg.enable (
    {
      systemd.user.services.wl-svg-bg = {
        Unit = {
          Description = "Animated SVG wallpaper (WebKitGTK on a layer-shell surface)";
          PartOf = [ config.wayland.systemd.target ];
          After = [ config.wayland.systemd.target ];
        };

        Service = {
          # WL_SVG_BG_SVG comes from Environment= below, overridden by the
          # EnvironmentFile the noctalia plugin writes when the user picks an SVG.
          ExecStart = "${cfg.package}/bin/wl-svg-bg --svg \${WL_SVG_BG_SVG}";
          Environment = [ "WL_SVG_BG_SVG=${cfg.svg}" ];
          EnvironmentFile = "-%h/.local/state/wl-svg-bg/env";
          Restart = "on-failure";
        };
      }
      # optionalAttrs rather than `Install = mkIf …`: depending on the
      # home-manager version the unit body may be a freeform attrset, where an
      # undischarged mkIf would leak `_type = "if"` into the generated unit file.
      # With noctalia active the plugin owns start/stop, so the session must not
      # also start the unit — that would race noctalia's own Background surface
      # at boot. Without noctalia, nothing else would ever start it.
      // lib.optionalAttrs (!cfg.noctalia) {
        Install.WantedBy = [ config.wayland.systemd.target ];
      };
    }
    # optionalAttrs, not mkIf: mkIf keeps the option path and still fails when
    # noctalia's module is not imported. optionalAttrs omits it entirely.
    // lib.optionalAttrs cfg.noctalia {
      programs.noctalia.settings.plugins = {
        # Declaring any source drops noctalia's built-in defaults
        # (config_validate.cpp:741), so re-assert them alongside ours.
        sources = [
          { kind = "git"; name = "official"; location = "https://github.com/noctalia-dev/official-plugins"; }
          { kind = "git"; name = "community"; location = "https://github.com/noctalia-dev/community-plugins"; }
          { kind = "path"; name = "wl-svg-bg"; location = "${plugin}"; }
        ];
        enabled = [ "theta/wl-svg-bg" ];
      };
    }
  );
}
