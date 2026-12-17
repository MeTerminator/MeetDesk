#[path = "../vendor/rustdesk/libs/scrap/src/wayland/pipewire/picker.rs"]
mod picker;

#[test]
fn pending_picker_tracks_its_original_desktop_grants() {
    use picker::{begin, update_desktop_grants};

    // Standalone capture has no broker.
    assert!(begin().active());
    update_desktop_grants([].into_iter());
    assert!(!begin().active());
    update_desktop_grants(["control", "view"].into_iter());
    let pending = begin();
    update_desktop_grants(["view", "control"].into_iter());
    assert!(pending.active());
    update_desktop_grants(["view", "other"].into_iter());
    assert!(pending.active());
    update_desktop_grants(["other"].into_iter());
    assert!(!pending.active());
    assert!(begin().active());
    update_desktop_grants(["control"].into_iter());
    assert!(!pending.active());
    let reopened = begin();
    update_desktop_grants([].into_iter());
    assert!(!reopened.active());
}
