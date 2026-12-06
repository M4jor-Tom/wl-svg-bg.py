# home-manager module: registers the wl-svg-bg noctalia plugin, so noctalia
# yields its Background surface on the outputs the renderer owns.
#
# Import this INSTEAD of home-module.nix (it imports that itself), and only in a
# configuration where noctalia's own home-manager module is imported — it writes
# programs.noctalia.settings, which has to be a declared option.
{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.wl-svg-bg;
  plugin = self.packages.${pkgs.stdenv.hostPlatform.system}.noctalia-plugin;
in
{
  _class = "homeManager";

  imports = [ (import ./home-module.nix { inherit self; }) ];

  config.programs = {
    # Unconditional on purpose: importing this module IS the statement that the
    # plugin owns the lifecycle. Keeping the definition unconditional also keeps
    # this module's contribution to `programs.*` a fixed shape, which is what
    # avoids the recursion described below.
    wl-svg-bg.pluginManagesLifecycle = true;

    noctalia.settings.plugins = lib.mkIf cfg.enable {
      # `source`, SINGULAR — it is a TOML array-of-tables key, read as
      # `(*pluginsTbl)["source"]` at config_validate.cpp:739. The C++ struct
      # field is named `sources`, which is NOT the config key: writing `sources`
      # here validates with only a warning and is then ignored, so the plugin
      # never loads and nothing starts the unit. Do not "correct" this to plural.
      #
      # Declaring any source drops noctalia's built-in defaults
      # (config_validate.cpp:741), so re-assert them alongside ours.
      source = [
        {
          kind = "git";
          name = "official";
          location = "https://github.com/noctalia-dev/official-plugins";
        }
        {
          kind = "git";
          name = "community";
          location = "https://github.com/noctalia-dev/community-plugins";
        }
        {
          kind = "path";
          name = "wl-svg-bg";
          location = "${plugin}";
        }
      ];
      enabled = [ "theta/wl-svg-bg" ];
    };

    # Seed the plugin's stored `svg` setting, but ONLY when one was pinned
    # declaratively — which is the exception, not the default.
    #
    # With no seed, plugin.toml's `default = ""` makes service.luau take its
    # "no SVG selected" branch on first boot: it notifies, claims nothing, and
    # starts nothing. That is the intended empty state, not a failure — the
    # user picks an SVG from the plugin's settings page and onConfigChanged
    # starts the renderer.
    #
    # Seeding unconditionally would fight the runtime picker. noctalia persists
    # picker changes to a separate state settings.toml that layers over this
    # read-only store config.toml, so clearing the field — the supported
    # off-switch, since onExit side effects are discarded — would be undone by
    # the next rebuild re-asserting the seed. Keep this gated.
    noctalia.settings.plugin_settings."theta/wl-svg-bg" = lib.mkIf (cfg.enable && cfg.svg != null) {
      svg = "${cfg.svg}";
    };
  };
}
