//! Live animated-SVG wallpaper for wlr-layer-shell compositors.
//!
//! Places one background-layer surface per monitor and loads the SVG in a
//! WebKit view, the only renderer that runs an SVG's CSS animation live.

mod page;
mod plan;
mod surface;

use std::{io, path::PathBuf};

use clap::{
    Parser,
    builder::{PathBufValueParser, TypedValueParser},
};
use gtk::{gio, glib, prelude::*};

// `about` and `version` come from Cargo.toml, so --help cannot drift from it.
#[derive(Parser)]
#[command(version, about)]
struct Cli {
    /// Path to the animated SVG.
    // The env fallback lets a transient unit carry the path in EnvironmentFile
    // instead of on a command line, which is what keeps a wallpaper under
    // "~/Pictures/My Wallpapers/" from being word-split into oblivion.
    #[arg(long, env = "WL_SVG_BG_SVG", value_parser = PathBufValueParser::new().try_map(svg_file))]
    svg: PathBuf,
}

/// An absolute path to an existing file.
///
/// Symlinks are deliberately left unresolved: an SVG linked out of the Nix
/// store keeps finding its relative resources next to the link.
fn svg_file(path: PathBuf) -> io::Result<PathBuf> {
    let path = std::path::absolute(path)?;
    path.metadata()?
        .is_file()
        .then_some(path)
        .ok_or_else(|| io::Error::other("not a regular file"))
}

fn main() -> glib::ExitCode {
    let Cli { svg } = Cli::parse();
    let html = page::html(&svg);

    let app = gtk::Application::builder()
        .application_id("org.bgsvg.Wallpaper")
        .flags(gio::ApplicationFlags::NON_UNIQUE)
        .build();
    app.connect_activate(move |app| surface::cover_monitors(app, &html));
    // clap has already consumed the command line; GTK must not parse it again.
    app.run_with_args::<&str>(&[])
}

#[cfg(test)]
mod tests {
    use std::ffi::OsStr;

    use clap::CommandFactory;

    use super::*;

    #[test]
    fn the_cli_definition_is_well_formed() {
        Cli::command().debug_assert();
    }

    /// The contract with `service.luau` and `home-module.nix`, read from the
    /// definition: setting the environment in a test is `unsafe` since 2024.
    #[test]
    fn svg_is_required_and_falls_back_to_the_units_variable() {
        let command = Cli::command();
        let svg = command
            .get_arguments()
            .find(|arg| arg.get_id() == "svg")
            .unwrap();
        assert!(svg.is_required_set());
        assert_eq!(svg.get_env(), Some(OsStr::new("WL_SVG_BG_SVG")));
    }

    #[test]
    fn a_missing_svg_is_rejected() {
        assert!(svg_file("/nonexistent/wall.svg".into()).is_err());
    }

    #[test]
    fn a_directory_is_rejected() {
        assert!(svg_file(std::env::temp_dir()).is_err());
    }

    #[test]
    fn an_empty_path_is_rejected() {
        assert!(svg_file(PathBuf::new()).is_err());
    }

    #[test]
    fn a_relative_svg_comes_back_absolute() {
        // Cargo runs tests from the package root.
        let path = svg_file("Cargo.toml".into()).unwrap();
        assert!(path.is_absolute() && path.ends_with("Cargo.toml"));
    }
}
