//! One sampler per project; each display shares the latest frame.
use gtk::{gio, glib, prelude::*};
use std::{
    cell::{Cell, RefCell},
    rc::{Rc, Weak},
};
use wallpaper_studio_ui::{Frames, Sampler};
use webkit6::{LoadEvent, WebView, prelude::*};

pub struct Playback {
    latest: RefCell<(u64, String)>,
    outputs: RefCell<Vec<Weak<Output>>>,
}

#[derive(Default)]
struct Cursor {
    ready: Cell<bool>,
    busy: Cell<bool>,
    attempted: Cell<u64>,
}

impl Cursor {
    fn begin(&self, revision: u64) -> bool {
        if !self.ready.get() || self.busy.get() || self.attempted.get() == revision {
            return false;
        }
        self.busy.set(true);
        self.attempted.set(revision);
        true
    }
}

struct Output {
    view: glib::WeakRef<WebView>,
    cursor: Cursor,
}

impl Playback {
    pub fn start(frames: Frames, svg: String) -> Rc<Self> {
        let feed = Rc::new(Self {
            latest: RefCell::new((1, svg)),
            outputs: RefCell::default(),
        });
        if frames.is_reactive() {
            sample(Rc::downgrade(&feed), frames);
        }
        feed
    }

    fn publish(self: &Rc<Self>, svg: String) {
        let revision = self.latest.borrow().0 + 1;
        self.latest.replace((revision, svg));
        for output in self.outputs.borrow().iter().filter_map(Weak::upgrade) {
            self.send(&output);
        }
    }

    pub fn attach(self: &Rc<Self>, view: &WebView) {
        let output = Rc::new(Output {
            view: view.downgrade(),
            cursor: Cursor::default(),
        });
        self.outputs.borrow_mut().retain(|o| o.strong_count() != 0);
        self.outputs.borrow_mut().push(Rc::downgrade(&output));
        let feed = self.clone();
        view.connect_load_changed(move |_, event| feed.loaded(&output, event));
    }

    fn loaded(self: &Rc<Self>, output: &Rc<Output>, event: LoadEvent) {
        if event == LoadEvent::Finished {
            output.cursor.ready.set(true);
            self.send(output);
        }
    }

    fn send(self: &Rc<Self>, output: &Rc<Output>) {
        let Some(view) = output.view.upgrade() else {
            return;
        };
        let frame = self.latest.borrow();
        if !output.cursor.begin(frame.0) {
            return;
        }
        let args = glib::VariantDict::new(None);
        args.insert("svgText", frame.1.as_str());
        drop(frame);
        let (feed, output) = (self.clone(), Rc::downgrade(output));
        view.call_async_javascript_function(
            "return window.updateWallpaper(svgText);",
            Some(&args.end()),
            None,
            None,
            gio::Cancellable::NONE,
            move |result| {
                feed.finished(&output, result.map(|v| v.to_boolean()));
            },
        );
    }

    fn finished(self: &Rc<Self>, output: &Weak<Output>, result: Result<bool, glib::Error>) {
        let Some(output) = output.upgrade() else {
            return;
        };
        match result {
            Ok(true) => (),
            Ok(false) => eprintln!("WebKit rejected a generated frame"),
            Err(e) => eprintln!("WebKit project update: {e}"),
        }
        output.cursor.busy.set(false);
        self.send(&output); // Only if a newer frame arrived in flight.
    }
}

fn sample(feed: Weak<Playback>, mut frames: Frames) {
    let mut sampler = Sampler::default();
    glib::timeout_add_seconds_local(1, move || {
        let Some(feed) = feed.upgrade() else {
            return glib::ControlFlow::Break;
        };
        match frames.step(&sampler.sample()) {
            Ok(Some(svg)) => feed.publish(svg),
            Err(e) => eprintln!("project update: {e}"),
            Ok(None) => (),
        }
        glib::ControlFlow::Continue
    });
}

#[cfg(test)]
mod wayland;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ready_outputs_skip_intermediate_frames_independently() {
        let a = Cursor::default();
        assert!(!a.begin(1));
        a.ready.set(true);
        assert!(a.begin(1));
        assert!(!a.begin(2));
        assert!(!a.begin(3));
        a.busy.set(false);
        assert!(a.begin(3));
        a.busy.set(false);
        assert!(!a.begin(3));
        let b = Cursor::default();
        b.ready.set(true);
        assert!(b.begin(3));
        assert!(!a.begin(3));
    }
}
