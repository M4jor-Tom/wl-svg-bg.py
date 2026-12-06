# home-manager module: runs wl-svg-bg as a systemd user service.
# noctalia integration lives in noctalia-module.nix, deliberately separate.
{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.wl-svg-bg;
in
{
  # Guard against being imported into a NixOS module set, where
  # systemd.user.services.<name>.Service is a different shape entirely.
  _class = "homeManager";

  options.programs.wl-svg-bg = {
    enable = lib.mkEnableOption "the wl-svg-bg animated SVG wallpaper";

    svg = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        An optional CSS-animated SVG to pin declaratively. Only the unit's
        `Environment=` fallback, which the noctalia plugin's `EnvironmentFile`
        shadows the moment the user picks an SVG.

        Leave null when the noctalia plugin is active — that is the normal case,
        and it makes the plugin's settings picker the only source of truth.
        Required without the plugin, since nothing else can supply an SVG.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.wl-svg-bg;
      defaultText = lib.literalExpression "wl-svg-bg.packages.\${system}.wl-svg-bg";
      description = "The wl-svg-bg package to run.";
    };

    pluginManagesLifecycle = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Keep the unit out of the session's wanted-by set because something else
        starts and stops it. Set to true by noctalia-module.nix, where the plugin
        owns the lifecycle; starting it from both would race noctalia's own
        Background surface at boot.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Without the plugin nothing else can supply an SVG, and Install.WantedBy
    # below would start a unit guaranteed to fail on an empty --svg.
    assertions = [
      {
        assertion = cfg.pluginManagesLifecycle || cfg.svg != null;
        message = ''
          programs.wl-svg-bg.svg is required unless the noctalia plugin manages
          the lifecycle. Either set it, or import homeModules.noctalia so the
          plugin's settings picker can supply the SVG at runtime.
        '';
      }
    ];

    systemd.user.services.wl-svg-bg = {
      Unit = {
        Description = "Animated SVG wallpaper (WebKitGTK on a layer-shell surface)";
        PartOf = [ config.wayland.systemd.target ];
        After = [ config.wayland.systemd.target ];
      };

      Service = {
        # WL_SVG_BG_SVG comes from Environment= below, overridden by the
        # EnvironmentFile the noctalia plugin writes when the user picks an SVG.
        # Verified on this system: EnvironmentFile does win over Environment.
        ExecStart = "${cfg.package}/bin/wl-svg-bg --svg \${WL_SVG_BG_SVG}";
        Environment = lib.optional (cfg.svg != null) "WL_SVG_BG_SVG=${cfg.svg}";
        EnvironmentFile = "-%h/.local/state/wl-svg-bg/env";
        Restart = "on-failure";
      };
    }
    # optionalAttrs is safe here: it shapes `systemd.*`, a different top-level
    # attribute from the `programs.*` that holds the option being read, so there
    # is no fixed-point cycle. Contrast Step 2.
    // lib.optionalAttrs (!cfg.pluginManagesLifecycle) {
      Install.WantedBy = [ config.wayland.systemd.target ];
    };
  };
}
