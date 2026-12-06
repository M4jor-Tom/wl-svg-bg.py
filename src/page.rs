//! The document each surface loads: the SVG, stretched over the viewport.

use std::path::Path;

use gtk::{gio, glib, prelude::*};

/// Wrap the SVG at `svg` in a page that fills the viewport with it.
///
/// `object-fit: cover` is what fills any resolution or aspect ratio without
/// letterboxing; loading the SVG directly would leave bars on a mismatch.
pub fn html(svg: &Path) -> String {
    // gio percent-encodes whatever a URI reserves, but a valid URI can still
    // hold what HTML reads as markup: a bare `&` opens a character reference.
    let uri = glib::markup_escape_text(&gio::File::for_path(svg).uri());
    format!(
        r#"<!doctype html><meta charset="utf-8">
<style>
  html, body {{ margin: 0; height: 100%; overflow: hidden; background: #000; }}
  img {{ width: 100vw; height: 100vh; object-fit: cover; display: block; }}
</style>
<img src="{uri}">
"#
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_svg_covers_the_viewport() {
        assert!(html(Path::new("/w.svg")).contains("object-fit: cover"));
    }

    #[test]
    fn a_plain_path_becomes_a_file_uri() {
        assert!(
            html(Path::new("/walls/aurora.svg"))
                .contains(r#"<img src="file:///walls/aurora.svg">"#)
        );
    }

    #[test]
    fn characters_a_uri_reserves_are_percent_encoded() {
        let page = html(Path::new("/My Wallpapers/50% #1.svg"));
        assert!(
            page.contains(r#"src="file:///My%20Wallpapers/50%25%20%231.svg""#),
            "{page}"
        );
    }

    #[test]
    fn an_ampersand_cannot_open_a_character_reference() {
        let page = html(Path::new("/a&lt.svg"));
        assert!(page.contains(r#"src="file:///a&amp;lt.svg""#), "{page}");
    }
}
