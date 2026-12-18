//! One-off screen reader announcements (`GPUI.Runtime.announce/4`): each window's latest
//! announcement is a live region of its own outside the app's template (a `status` node
//! with the text as its name and value, the politeness as its `live`), drawn invisibly
//! over the window's content. Every announcement is a new node, so the platform adapters
//! (AccessKit's macOS, Windows and AT-SPI ones) announce it as they do a live region that
//! appears with its text, even when it repeats the last one; the next announcement
//! replaces it.

use crate::gpui;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

struct Announcement {
    seq: u64,
    text: String,
    live: gpui::accesskit::Live,
}

/// Every window's latest announcement, kept by the runtime.
#[derive(Default)]
pub(crate) struct Announcements {
    latest: Mutex<HashMap<u64, Announcement>>,
    seq: AtomicU64,
}

impl Announcements {
    /// Makes `text` the window's announcement: `assertive` interrupts what the screen
    /// reader is saying, else it waits its turn (polite).
    pub(crate) fn announce(&self, window_id: u64, text: String, assertive: bool) {
        let seq = self.seq.fetch_add(1, Ordering::Relaxed) + 1;
        let live = if assertive {
            gpui::accesskit::Live::Assertive
        } else {
            gpui::accesskit::Live::Polite
        };
        if let Ok(mut latest) = self.latest.lock() {
            latest.insert(window_id, Announcement { seq, text, live });
        }
    }

    /// The window closed.
    pub(crate) fn forget(&self, window_id: u64) {
        if let Ok(mut latest) = self.latest.lock() {
            latest.remove(&window_id);
        }
    }

    /// The window's announcement node, if it has announced anything.
    pub(crate) fn node(&self, window_id: u64) -> Option<gpui::AnyElement> {
        use gpui::{InteractiveElement, IntoElement, StatefulInteractiveElement, Styled};

        let latest = self.latest.lock().ok()?;
        let announcement = latest.get(&window_id)?;
        let text = announcement.text.clone();
        let live = announcement.live;
        Some(
            gpui::div()
                .id(("gpui-announcement", announcement.seq as usize))
                .absolute()
                .size_0()
                .overflow_hidden()
                .role(gpui::accesskit::Role::Status)
                .aria_label(text.clone())
                // macOS (AccessKit's NSAccessibility adapter) announces a live region's
                // value, Windows and AT-SPI its name.
                .aria_value(text)
                .a11y_synthetic_children(move |builder| builder.parent_node().set_live(live))
                .into_any_element(),
        )
    }
}
