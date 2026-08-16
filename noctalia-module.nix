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
  _class = "homeManager";

  imports = [ (import ./home-module.nix { inherit self; }) ];

  config = {
    # Unconditional on purpose: importing this module IS the statement that the
    # plugin owns the lifecycle. Keeping the definition unconditional also keeps
    # this module's contribution to `programs.*` a fixed shape, which is what
    # avoids the recursion described below.
    programs.wl-svg-bg.pluginManagesLifecycle = true;

    programs.noctalia.settings.plugins = lib.mkIf cfg.enable {
      # `source`, SINGULAR — it is a TOML array-of-tables key, read as
      # `(*pluginsTbl)["source"]` at config_validate.cpp:739. The C++ struct
      # field is named `sources`, which is NOT the config key: writing `sources`
      # here validates with only a warning and is then ignored, so the plugin
      # never loads and nothing starts the unit. Do not "correct" this to plural.
      #
      # Declaring any source drops noctalia's built-in defaults
      # (config_validate.cpp:741), so re-assert them alongside ours.
      source = [
        { kind = "git"; name = "official"; location = "https://github.com/noctalia-dev/official-plugins"; }
        { kind = "git"; name = "community"; location = "https://github.com/noctalia-dev/community-plugins"; }
        { kind = "path"; name = "wl-svg-bg"; location = "${plugin}"; }
      ];
      enabled = [ "theta/wl-svg-bg" ];
    };

    # Seed the plugin's stored `svg` setting from our own `cfg.svg`.
    #
    # plugin.toml declares `svg` with `default = ""`. On first boot
    # service.luau's activate("start") reads that empty default and takes the
    # "no SVG selected" branch: it notifies and returns WITHOUT starting the
    # unit. Nothing else starts it either, since Install.WantedBy is
    # suppressed above (the plugin owns the lifecycle) — so without this seed
    # nothing ever renders and the only clue is a transient notification.
    #
    # This does not fight the runtime picker: home-manager makes config.toml
    # a read-only store symlink, but noctalia persists picker changes to a
    # separate settings.toml that layers on top, so this is only the
    # first-boot default. Do not delete this as "redundant" with cfg.svg.
    programs.noctalia.settings.plugin_settings."theta/wl-svg-bg" = lib.mkIf cfg.enable {
      svg = "${cfg.svg}";
    };
  };
}
