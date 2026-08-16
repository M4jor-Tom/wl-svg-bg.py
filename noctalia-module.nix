# home-manager module: registers the wl-svg-bg noctalia plugin, so noctalia
# yields its Background surface on the outputs the renderer owns.
#
# Import this INSTEAD of home-module.nix (it imports that itself), and only in a
# configuration where noctalia's own home-manager module is imported — it writes
# programs.noctalia.settings, which has to be a declared option.
{ self }:
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.wl-svg-bg;
  plugin = self.packages.${pkgs.stdenv.hostPlatform.system}.noctalia-plugin;
in
{
  imports = [ (import ./home-module.nix { inherit self; }) ];

  config = {
    # Unconditional on purpose: importing this module IS the statement that the
    # plugin owns the lifecycle. Keeping the definition unconditional also keeps
    # this module's contribution to `programs.*` a fixed shape, which is what
    # avoids the recursion described below.
    programs.wl-svg-bg.pluginManagesLifecycle = true;

    programs.noctalia.settings.plugins = lib.mkIf cfg.enable {
      # Declaring any source drops noctalia's built-in defaults
      # (config_validate.cpp:741), so re-assert them alongside ours.
      sources = [
        { kind = "git"; name = "official"; location = "https://github.com/noctalia-dev/official-plugins"; }
        { kind = "git"; name = "community"; location = "https://github.com/noctalia-dev/community-plugins"; }
        { kind = "path"; name = "wl-svg-bg"; location = "${plugin}"; }
      ];
      enabled = [ "theta/wl-svg-bg" ];
    };
  };
}
