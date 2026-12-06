//! The GTK shell: one WebKit view per monitor on the Wayland background layer,
//! kept in step with the monitors as they come and go.

use std::{cell::RefCell, collections::BTreeMap};

use gtk::{gdk, gio, prelude::*};
use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use webkit6::prelude::*;

use crate::plan::Plan;

/// Anchoring all four edges is what stretches the surface over the output.
const EVERY_EDGE: [Edge; 4] = [Edge::Left, Edge::Right, Edge::Top, Edge::Bottom];

type Surfaces = BTreeMap<String, gtk::ApplicationWindow>;

/// Cover every monitor with `html`, now and after every hotplug.
#[expect(
    clippy::expect_used,
    reason = "GTK opens the display before it emits `activate`"
)]
pub fn cover_monitors(app: &gtk::Application, html: &str) {
    let monitors = gdk::Display::default()
        .expect("`activate` runs with a display")
        .monitors();
    // GTK quits when the last window closes, which would end us during a
    // transient zero-monitor state: every output asleep, or a lone monitor
    // unplugged. Held for as long as the handler below is connected.
    let hold = app.hold();
    let (app, html, surfaces) = (app.clone(), html.to_owned(), RefCell::default());
    let sync = move |monitors: &gio::ListModel| {
        let _keep_running = &hold;
        sync(&app, monitors, &html, &mut surfaces.borrow_mut());
    };
    sync(&monitors);
    monitors.connect_items_changed(move |monitors, _, _, _| sync(monitors));
}

fn sync(app: &gtk::Application, monitors: &gio::ListModel, html: &str, surfaces: &mut Surfaces) {
    let live: BTreeMap<String, gdk::Monitor> = monitors
        .iter::<gdk::Monitor>()
        .flatten()
        .enumerate()
        // Wayland always names the connector; the fallback only keeps two
        // unnamed monitors from collapsing onto one key.
        .map(|(i, monitor)| {
            let name = monitor
                .connector()
                .map_or_else(|| format!("<unnamed-{i}>"), String::from);
            (name, monitor)
        })
        .collect();

    let plan = Plan::between(
        &live.keys().cloned().collect(),
        &surfaces.keys().cloned().collect(),
    );
    plan.drop
        .iter()
        .filter_map(|name| surfaces.remove(name))
        .for_each(|window| window.destroy());
    surfaces.extend(
        live.into_iter()
            .filter(|(name, _)| plan.add.contains(name))
            .map(|(name, monitor)| (name, surface(app, &monitor, html))),
    );
}

fn surface(app: &gtk::Application, monitor: &gdk::Monitor, html: &str) -> gtk::ApplicationWindow {
    // The wrapper is loaded from a string under a `file:` base, and WebKit
    // treats that as a different origin from the `file:` SVG unless told not to.
    let settings = webkit6::Settings::builder()
        .allow_file_access_from_file_urls(true)
        .build();
    let view = webkit6::WebView::builder().settings(&settings).build();
    view.load_html(html, Some("file:///"));

    let window = gtk::ApplicationWindow::builder()
        .application(app)
        .child(&view)
        .build();
    window.init_layer_shell();
    window.set_monitor(Some(monitor));
    window.set_layer(Layer::Background);
    for edge in EVERY_EDGE {
        window.set_anchor(edge, true);
    }
    // -1: ignore other surfaces' exclusive zones, so a bar does not shrink us.
    window.set_exclusive_zone(-1);
    window.set_keyboard_mode(KeyboardMode::None);
    window.present();
    window
}
