//! Real WebKit and layer-shell; only the CPU readings are synthetic.
#![expect(
    clippy::future_not_send,
    reason = "GTK widgets are confined to the GLib main context"
)]
use super::*;
use crate::{page::Content, surface};
use std::{path::PathBuf, process::Command, time::Duration};
use wallpaper_studio_ui::{Samples, load_project};

async fn wait_js(view: &WebView, expression: &str) {
    let deadline = std::time::Instant::now() + Duration::from_secs(8);
    loop {
        if view
            .evaluate_javascript_future(expression, None, None)
            .await
            .is_ok_and(|v| v.to_boolean())
        {
            return;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "WebKit condition timed out: {expression}"
        );
        glib::timeout_future(Duration::from_millis(50)).await;
    }
}

async fn views(app: &gtk::Application, count: usize) -> Vec<WebView> {
    for _ in 0..100 {
        let windows = app.windows();
        if windows.len() == count {
            return windows
                .iter()
                .map(|w| w.child().unwrap().downcast::<WebView>().unwrap())
                .collect();
        }
        glib::timeout_future(Duration::from_millis(50)).await;
    }
    unreachable!("monitor count did not become {count}")
}

fn sway(args: &[&str]) {
    let out = Command::new("swaymsg").args(args).output().unwrap();
    assert!(out.status.success(), "{out:?}");
}

fn render(frames: &mut Frames, cpu: f64) -> String {
    frames
        .step(&Samples {
            cpu: Some(cpu),
            ..Samples::default()
        })
        .unwrap()
        .unwrap()
}

const WATCH: &str = r"(() => {
    const node = document.querySelector('.zspin'), spin = node?.getAnimations()[0];
    const progress = () => spin.effect.getComputedTiming().progress;
    if (!spin || spin.effect.getTiming().duration !== 10000 || progress() < 0.03) return false;
    window.oldNode = node;
    const update = window.updateWallpaper;
    window.updateWallpaper = svg => {
        const before = progress(), ok = update(svg);
        window.continuous = node === document.querySelector('.zspin') && spin === node.getAnimations()[0]
            && Math.abs(before - progress()) < 0.012 && spin.effect.getTiming().duration === 5000;
        return ok;
    };
    return true;
})()";

async fn exercise(app: &gtk::Application, feed: &Rc<Playback>, frames: &mut Frames) {
    let first = views(app, 1).await.remove(0);
    wait_js(&first, WATCH).await;
    feed.publish(render(frames, 100.));
    wait_js(&first, "window.continuous === true").await;
    sway(&["create_output"]);
    let displays = views(app, 2).await;
    for view in displays {
        wait_js(&view,"document.querySelector('.zspin')?.getAnimations()[0]?.effect.getTiming().duration===5000").await;
    }
    wait_js(&first, "window.oldNode===document.querySelector('.zspin')").await;
    sway(&["output", "HEADLESS-2", "disable"]);
    let survivor = views(app, 1).await.remove(0);
    assert_eq!(survivor, first);
    feed.publish(render(frames, 0.));
    wait_js(
        &first,
        "window.oldNode?.getAnimations()[0]?.effect.getTiming().duration===10000",
    )
    .await;
}

#[test]
#[ignore = "use tests/project-wayland.sh with a private headless compositor"]
fn changes_speed_and_hotplugs() {
    let root = PathBuf::from(std::env::var_os("PATCH_BAY_TEST_DIR").unwrap());
    assert_eq!(
        PathBuf::from(std::env::var_os("XDG_RUNTIME_DIR").unwrap()),
        root.join("run")
    );
    assert!(PathBuf::from(std::env::var_os("SWAYSOCK").unwrap()).starts_with(root.join("run")));
    let project = load_project(&root.join("config/wallpaper.studio.ui/active.json")).unwrap();
    let mut frames = Frames::new(project);
    let feed = Rc::new(Playback {
        latest: RefCell::new((1, render(&mut frames, 0.))),
        outputs: RefCell::default(),
    });
    gtk::init().unwrap();
    let app = gtk::Application::builder()
        .flags(gio::ApplicationFlags::NON_UNIQUE)
        .build();
    app.register(gio::Cancellable::NONE).unwrap();
    surface::cover_monitors(&app, Content::Project(feed.clone()));
    glib::MainContext::default().block_on(exercise(&app, &feed, &mut frames));
}
