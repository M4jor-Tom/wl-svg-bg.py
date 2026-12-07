//! Live SVG wallpaper for wlr-layer-shell compositors.
mod input;
mod page;
mod plan;
mod playback;
mod surface;

use clap::Parser;
use gtk::{gio, glib, prelude::*};
use std::cell::RefCell;

fn content(input: input::Input) -> page::Content {
    match input {
        input::Input::Svg(path) => page::Content::File(page::html(&path)),
        input::Input::Project(frames, svg) => {
            page::Content::Project(playback::Playback::start(frames, svg))
        }
    }
}

fn main() -> glib::ExitCode {
    let input = RefCell::new(Some(
        input::Cli::parse().prepare().unwrap_or_else(|e| e.exit()),
    ));
    let app = gtk::Application::builder()
        .application_id("org.bgsvg.Wallpaper")
        .flags(gio::ApplicationFlags::NON_UNIQUE)
        .build();
    app.connect_activate(move |app| {
        if let Some(source) = input.take() {
            surface::cover_monitors(app, content(source));
        }
    });
    app.run_with_args::<&str>(&[])
}
