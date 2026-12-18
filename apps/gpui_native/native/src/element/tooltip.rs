//! `title` tooltips: an element's title drawn in the window under it once the pointer has
//! rested on the element, or the element has had keyboard focus, for `SHOW_DELAY` of
//! animation time (`gpui::animation_clock`: the inspector's `clock` and a native test's
//! `advance` step it). Leaving (pointer and focus both gone), pressing on the element or
//! Escape hides it; after a press or Escape it stays hidden until both have left.

use crate::{gpui, SharedRuntime};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, Weak};
use std::time::Duration;

/// How long the pointer rests (or focus stays) before the tooltip shows.
pub(crate) const SHOW_DELAY: Duration = Duration::from_millis(500);

/// A tooltip's (window, element id).
type Key = (u64, String);

#[derive(Default)]
struct Tip {
    hovered: bool,
    focused: bool,
    /// Pressed or Escape: hidden until the pointer and focus have left.
    dismissed: bool,
    waiting: bool,
    shown: bool,
    /// The number of the wait in progress: a wait that finds another number (or none
    /// waiting) was overtaken. Unique across tips, so a tip made anew after its state was
    /// dropped never takes an old wait's number.
    generation: u64,
}

/// What a change asks for.
enum Next {
    Nothing,
    Redraw,
    Wait(u64),
}

impl Tip {
    fn settle(&mut self, generations: &AtomicU64) -> Next {
        if !self.hovered && !self.focused {
            self.dismissed = false;
        }
        let wanted = (self.hovered || self.focused) && !self.dismissed;
        if wanted && !self.shown && !self.waiting {
            self.waiting = true;
            self.generation = generations.fetch_add(1, Ordering::Relaxed) + 1;
            Next::Wait(self.generation)
        } else if !wanted && (self.shown || self.waiting) {
            let redraw = self.shown;
            self.shown = false;
            self.waiting = false;
            if redraw {
                Next::Redraw
            } else {
                Next::Nothing
            }
        } else {
            Next::Nothing
        }
    }

    fn idle(&self) -> bool {
        !(self.hovered || self.focused || self.dismissed || self.waiting || self.shown)
    }
}

/// Every window's tooltips, kept by the runtime.
#[derive(Default)]
pub(crate) struct Tooltips {
    tips: Mutex<HashMap<Key, Tip>>,
    /// The last wait's number.
    generations: AtomicU64,
    /// Windows whose Escape key hides their tooltips.
    escape_watched: Mutex<HashSet<u64>>,
}

impl Tooltips {
    fn shown(&self, key: &Key) -> bool {
        self.tips
            .lock()
            .map(|tips| tips.get(key).is_some_and(|tip| tip.shown))
            .unwrap_or(false)
    }

    fn update(&self, key: &Key, change: impl FnOnce(&mut Tip)) -> Next {
        let Ok(mut tips) = self.tips.lock() else {
            return Next::Nothing;
        };
        let tip = tips.entry(key.clone()).or_default();
        change(tip);
        let next = tip.settle(&self.generations);
        if tip.idle() {
            tips.remove(key);
        }
        next
    }

    /// The wait numbered `generation` ended: shows the tooltip if nothing overtook it.
    fn show(&self, key: &Key, generation: u64) -> bool {
        self.tips
            .lock()
            .map(|mut tips| match tips.get_mut(key) {
                Some(tip) if tip.waiting && tip.generation == generation => {
                    tip.waiting = false;
                    tip.shown = true;
                    true
                }
                _ => false,
            })
            .unwrap_or(false)
    }

    /// Escape in `window_id`: hides its tooltips. True when one was shown.
    fn dismiss_window(&self, window_id: u64) -> bool {
        let Ok(mut tips) = self.tips.lock() else {
            return false;
        };
        let mut redraw = false;
        for ((window, _id), tip) in tips.iter_mut() {
            if *window == window_id && (tip.shown || tip.waiting) {
                tip.dismissed = true;
                redraw |= matches!(tip.settle(&self.generations), Next::Redraw);
            }
        }
        redraw
    }

    /// The window closed.
    pub(crate) fn forget(&self, window_id: u64) {
        if let Ok(mut tips) = self.tips.lock() {
            tips.retain(|(window, _id), _tip| *window != window_id);
        }
        if let Ok(mut watched) = self.escape_watched.lock() {
            watched.remove(&window_id);
        }
    }
}

fn apply(
    next: Next,
    runtime: &SharedRuntime,
    key: &Key,
    window: &mut gpui::Window,
    cx: &mut gpui::App,
) {
    match next {
        Next::Nothing => {}
        Next::Redraw => window.refresh(),
        Next::Wait(generation) => {
            let executor = cx.background_executor().clone();
            let runtime = std::sync::Arc::downgrade(runtime);
            let key = key.clone();
            window
                .spawn(cx, async move |cx| {
                    gpui::animation_clock::timer(&executor, SHOW_DELAY).await;
                    let shown = runtime
                        .upgrade()
                        .is_some_and(|runtime| runtime.tooltips.show(&key, generation));
                    if shown {
                        let _ = cx.update(|window, _cx| window.refresh());
                    }
                })
                .detach();
        }
    }
}

/// Hides `window_id`'s tooltips on Escape, wherever focus is (once per window).
fn watch_escape(
    runtime: &SharedRuntime,
    window_id: u64,
    window: &gpui::Window,
    cx: &mut gpui::App,
) {
    let first = runtime
        .tooltips
        .escape_watched
        .lock()
        .map(|mut watched| watched.insert(window_id))
        .unwrap_or(false);
    if !first {
        return;
    }
    let handle = window.window_handle();
    let runtime: Weak<_> = std::sync::Arc::downgrade(runtime);
    cx.observe_keystrokes(move |event, window, _cx| {
        if event.keystroke.key == "escape" && window.window_handle() == handle {
            if let Some(runtime) = runtime.upgrade() {
                if runtime.tooltips.dismiss_window(window_id) {
                    window.refresh();
                }
            }
        }
    })
    .detach();
}

/// The tooltip's colours: the app's theme (gpui-component's popover colours) or, without
/// components, the window's light or dark appearance.
fn colors(window: &gpui::Window, cx: &gpui::App) -> (gpui::Hsla, gpui::Hsla, gpui::Hsla) {
    #[cfg(feature = "components")]
    {
        use gpui_component::ActiveTheme;

        let _ = window;
        let theme = cx.theme();
        (theme.popover, theme.popover_foreground, theme.border)
    }
    #[cfg(not(feature = "components"))]
    {
        let _ = cx;
        match window.appearance() {
            gpui::WindowAppearance::Dark | gpui::WindowAppearance::VibrantDark => (
                gpui::rgb(0x262626).into(),
                gpui::rgb(0xfafafa).into(),
                gpui::rgb(0x404040).into(),
            ),
            _ => (
                gpui::rgb(0xffffff).into(),
                gpui::rgb(0x0a0a0a).into(),
                gpui::rgb(0xe5e5e5).into(),
            ),
        }
    }
}

/// An invisible layer over an element with a `title`, watching the pointer, its focus and
/// presses, with the tooltip under it while shown. `element_id` keys its state;
/// `inspect_index` (inspection on) records the shown tooltip for the inspector.
pub(crate) fn tooltip_layer(
    element_id: String,
    title: String,
    focus: Option<gpui::FocusHandle>,
    inspect_index: Option<u32>,
    context: &mut super::ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement, Styled};

    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    let key: Key = (window_id, element_id);
    watch_escape(&runtime, window_id, context.window, context.cx);
    // A focus change redraws the window, so it is seen here, before the tooltip is drawn.
    let focused = focus
        .as_ref()
        .is_some_and(|focus| focus.is_focused(context.window));
    let next = runtime.tooltips.update(&key, |tip| tip.focused = focused);
    apply(next, &runtime, &key, context.window, context.cx);
    let tooltip = runtime
        .tooltips
        .shown(&key)
        .then(|| tooltip(title, &key.1, inspect_index, context));

    let watcher = gpui::canvas(
        |bounds, window, _cx| window.insert_hitbox(bounds, gpui::HitboxBehavior::Normal),
        move |_bounds, hitbox, window, _cx| {
            let (move_runtime, move_key, move_hitbox) =
                (runtime.clone(), key.clone(), hitbox.clone());
            window.on_mouse_event(move |_event: &gpui::MouseMoveEvent, phase, window, cx| {
                if phase == gpui::DispatchPhase::Bubble {
                    let hovered = move_hitbox.is_hovered(window);
                    let next = move_runtime
                        .tooltips
                        .update(&move_key, |tip| tip.hovered = hovered);
                    apply(next, &move_runtime, &move_key, window, cx);
                }
            });
            let (down_runtime, down_key) = (runtime.clone(), key.clone());
            window.on_mouse_event(move |_event: &gpui::MouseDownEvent, phase, window, cx| {
                if phase == gpui::DispatchPhase::Bubble && hitbox.is_hovered(window) {
                    let next = down_runtime
                        .tooltips
                        .update(&down_key, |tip| tip.dismissed = true);
                    apply(next, &down_runtime, &down_key, window, cx);
                }
            });
            window.on_mouse_event(move |_event: &gpui::MouseExitEvent, phase, window, cx| {
                if phase == gpui::DispatchPhase::Bubble {
                    let next = runtime.tooltips.update(&key, |tip| tip.hovered = false);
                    apply(next, &runtime, &key, window, cx);
                }
            });
        },
    )
    .absolute()
    .inset_0();

    gpui::div()
        .absolute()
        .inset_0()
        .child(watcher)
        .children(tooltip)
        .into_any_element()
}

/// The shown tooltip: below the element (above it, or moved in, where the window ends),
/// drawn over everything else.
fn tooltip(
    title: String,
    element_id: &str,
    inspect_index: Option<u32>,
    context: &mut super::ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{
        px, InteractiveElement, IntoElement, ParentElement, StatefulInteractiveElement, Styled,
    };

    let scale = context.runtime.ui_scale();
    let (background, foreground, border) = colors(context.window, context.cx);
    let observer = inspect_index.map(|index| {
        crate::inspect::element_observer(
            crate::inspect::InspectMeta {
                index,
                tag: "tooltip".to_string(),
                role: Some("tooltip".to_string()),
                label: Some(title.clone()),
                ..Default::default()
            },
            context.runtime.clone(),
            context.window_id,
        )
    });
    let bubble = gpui::div()
        .id(format!(
            "gpui-elixir-tooltip-{}-{element_id}",
            context.window_id
        ))
        .role(gpui::Role::Tooltip)
        .aria_label(title.clone())
        .mt(px(4.0 * scale))
        .max_w(px(320.0 * scale))
        .px(px(8.0 * scale))
        .py(px(4.0 * scale))
        .rounded(px(6.0 * scale))
        .border_1()
        .border_color(border)
        .bg(background)
        .text_color(foreground)
        .text_sm()
        .shadow_md()
        .child(title)
        .children(observer);
    gpui::div()
        .absolute()
        .top(gpui::relative(1.0))
        .left_0()
        .child(
            gpui::deferred(
                gpui::anchored()
                    .snap_to_window_with_margin(px(4.0 * scale))
                    .child(bubble),
            )
            .with_priority(1),
        )
        .into_any_element()
}
