//! Select and validate exactly one input before GTK can take over an output.
use std::{io, path::PathBuf};

use clap::{CommandFactory, Parser, error::ErrorKind};
use wallpaper_studio_ui::{Frames, Samples, load_project};

#[derive(Parser)]
#[command(version, about)]
pub struct Cli {
    /// SVG file (defaults to `$WL_SVG_BG_SVG` when neither option is given).
    #[arg(long, conflicts_with = "project")]
    svg: Option<PathBuf>,
    /// Saved Patch Bay project. Restart to pick up later saves.
    #[arg(long)]
    project: Option<PathBuf>,
}

pub enum Input {
    Svg(PathBuf),
    Project(Frames, String),
}

impl Cli {
    pub fn prepare(self) -> Result<Input, clap::Error> {
        if let Some(path) = self.project {
            return preflight(path, |p| project_input(&p));
        }
        if let Some(svg) = self.svg {
            return preflight(svg, |p| Ok(Input::Svg(p)));
        }
        if let Some(path) = std::env::var_os("WL_SVG_BG_INPUT") {
            return preflight(path.into(), picked_input);
        }
        let svg = std::env::var_os("WL_SVG_BG_SVG")
            .map(PathBuf::from)
            .ok_or_else(|| {
                Self::command().error(
                    ErrorKind::MissingRequiredArgument,
                    "pass --svg or --project",
                )
            })?;
        preflight(svg, |path| Ok(Input::Svg(path)))
    }
}

fn picked_input(path: PathBuf) -> io::Result<Input> {
    match path.extension().and_then(|ext| ext.to_str()) {
        Some(ext) if ext.eq_ignore_ascii_case("svg") => Ok(Input::Svg(path)),
        Some(ext) if ext.eq_ignore_ascii_case("json") => project_input(&path),
        _ => Err(io::Error::other("expected .svg or .json")),
    }
}

fn project_input(path: &std::path::Path) -> io::Result<Input> {
    let mut frames = Frames::new(load_project(path)?);
    let svg = frames
        .step(&Samples::default())
        .map_err(io::Error::other)?
        .ok_or_else(|| io::Error::other("no initial frame"))?;
    Ok(Input::Project(frames, svg))
}

fn preflight(
    path: PathBuf,
    open: impl FnOnce(PathBuf) -> io::Result<Input>,
) -> Result<Input, clap::Error> {
    let label = path.display().to_string();
    std::path::absolute(path)
        .and_then(|p| {
            if !p.metadata()?.is_file() {
                return Err(io::Error::other("not a regular file"));
            }
            open(p)
        })
        .map_err(|e| Cli::command().error(ErrorKind::ValueValidation, format!("{label}: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_definition_is_valid() {
        Cli::command().debug_assert();
    }

    #[test]
    fn rejects_empty_missing_and_directory_paths() {
        for path in ["", "/nonexistent/wall.svg", "."] {
            assert!(preflight(path.into(), |p| Ok(Input::Svg(p))).is_err());
        }
    }

    #[test]
    fn relative_paths_remain_unresolved_but_absolute() {
        let input = preflight("Cargo.toml".into(), |p| Ok(Input::Svg(p))).unwrap();
        assert!(matches!(input, Input::Svg(p) if p.is_absolute() && p.ends_with("Cargo.toml")));
    }
}
