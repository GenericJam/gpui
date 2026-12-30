//! `<scroll>` containers: the offset they keep between frames, the offset the view asks
//! for (`scroll_request` with `scroll_top` or `scroll_to`), throttled `phx-scroll`
//! reports, and the scrollbar, which `UI.data_table` and `UI.virtual_list` draw too when
//! asked to (`collection_scrollbar`).
//!
//! A container's state lives in its window's element state under its id, so it belongs to
//! that window of that runtime and goes (offset included) with the first frame drawn
//! without the container, as gpui's own element state does.

use crate::event::ScrollGeometry;
use crate::*;
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    time::Duration,
};

/// `phx-scroll` reports are at most this far apart; a burst's last offset always follows.
const REPORT_INTERVAL: Duration = Duration::from_millis(50);
/// The scrollbar's gutter, in template points.
const SCROLLBAR_WIDTH: f32 = 10.0;
/// The thumb's thickness inside the gutter and its shortest length, in template points.
const THUMB_WIDTH: f32 = 6.0;
const MIN_THUMB_LENGTH: f32 = 18.0;
/// A thumb drawn over the content: what it leaves free at its side and at the view's ends.
const OVER_SIDE: f32 = 4.0;
const OVER_ENDS: f32 = 6.0;

/// Where a container's scrollbar is drawn while its content overflows.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Scrollbar {
    Hidden,
    /// Beside the content, in a gutter laid out this wide this frame (window points; 0
    /// until the overflow has been laid out).
    Gutter(f32),
    /// Over the content's right edge, taking no room (`scrollbar="always"`).
    Over,
}

impl Scrollbar {
    pub(crate) fn gutter(self) -> f32 {
        match self {
            Self::Gutter(width) => width,
            Self::Hidden | Self::Over => 0.0,
        }
    }
}

#[derive(Default)]
pub(crate) struct ScrollState {
    pub(crate) handle: gpui::ScrollHandle,
    /// The last `scroll_request` applied.
    request: u64,
    /// The id of an element inside to scroll into view this frame (`scroll_to`).
    reveal: Option<String>,
    report: Report,
    /// Where on the thumb the pointer holds it while dragging, from the thumb's top.
    grab: Option<f32>,
    hovered: bool,
}

#[derive(Default)]
struct Report {
    sent: Option<ScrollGeometry>,
    latest: Option<ScrollGeometry>,
    /// The executor's clock: the deterministic one in native tests.
    sent_at: Option<gpui::animation_clock::Instant>,
    timer: bool,
    /// The `phx-scroll` the container was last drawn with: a held report goes to it only.
    event: Option<String>,
}

pub(crate) type SharedScroll = Rc<RefCell<ScrollState>>;

/// The scroll state of the container `id` renders, from the window's element state.
pub(crate) fn state(id: &str, window: &mut gpui::Window) -> SharedScroll {
    let key = gpui::ElementId::Name(format!("gpui-elixir-scroll-state-{id}").into());
    window.with_global_id(key, |global_id, window| {
        window.with_element_state(global_id, |state: Option<SharedScroll>, _window| {
            let state = state.unwrap_or_default();
            (state.clone(), state)
        })
    })
}

/// Applies a new `scroll_request`: scroll to `scroll_to` (`"top"`, `"bottom"` or the id
/// of an element inside) or else to `scroll_top` (window points from the top).
pub(crate) fn apply_request(state: &SharedScroll, request: u64, top: f32, to: Option<String>) {
    let mut state = state.borrow_mut();
    if request == 0 || state.request == request {
        return;
    }
    state.request = request;
    state.reveal = None;
    let mut offset = state.handle.offset();
    match to.as_deref() {
        Some("bottom") => state.handle.scroll_to_bottom(),
        Some("top") => {
            offset.y = gpui::px(0.);
            state.handle.set_offset(offset);
        }
        Some(_id) => state.reveal = to,
        // Clamped to the content when the container is laid out.
        None => {
            offset.y = gpui::px(-top.max(0.0));
            state.handle.set_offset(offset);
        }
    }
}

/// The element id a container's children should look for to scroll into view.
pub(crate) fn pending_reveal(state: &SharedScroll) -> Option<String> {
    state.borrow().reveal.clone()
}

/// A child for the element `id` asked to be revealed: once laid out, it scrolls the
/// container the least that shows it whole (its top, when it is taller than the view).
pub(crate) fn revealer(state: SharedScroll, id: String) -> gpui::AnyElement {
    use gpui::{IntoElement, Styled};

    gpui::canvas(
        move |target, window, cx| {
            let state = state.borrow_mut();
            if state.reveal.as_deref() != Some(id.as_str()) {
                return;
            }
            let view = state.handle.bounds();
            let mut offset = state.handle.offset();
            if target.size.height > view.size.height || target.top() < view.top() {
                offset.y += view.top() - target.top();
            } else if target.bottom() > view.bottom() {
                offset.y -= target.bottom() - view.bottom();
            }
            if offset != state.handle.offset() {
                state.handle.set_offset(offset);
                redraw_after_frame(window, cx);
            }
        },
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

/// The scrollbar of a `<scroll>`: `shown` in a gutter it takes, in window points, while the
/// content overflows, or `always` over the content.
pub(crate) fn scrollbar(
    state: &SharedScroll,
    shown: bool,
    always: bool,
    ui_scale: f32,
) -> Scrollbar {
    let overflows = f32::from(state.borrow().handle.max_offset().y) > 0.0;
    match (shown, always) {
        (_, true) => Scrollbar::Over,
        (true, false) if overflows => Scrollbar::Gutter(SCROLLBAR_WIDTH * ui_scale),
        (true, false) => Scrollbar::Gutter(0.0),
        (false, false) => Scrollbar::Hidden,
    }
}

/// The view a scrollbar belongs to: that of `rows`, as wide as `columns` when these scroll
/// sideways on their own (a data table's).
pub(crate) fn view(
    rows: &gpui::ScrollHandle,
    columns: Option<&gpui::ScrollHandle>,
) -> gpui::Bounds<gpui::Pixels> {
    let mut view = rows.bounds();
    if let Some(columns) = columns {
        view.origin.x = columns.bounds().origin.x;
        view.size.width = columns.bounds().size.width;
    }
    view
}

/// Where the thumb is drawn for a view of `view` scrolled `offset` of `max` points down:
/// `(track, thumb)`. None when nothing overflows or no scrollbar is shown.
pub(crate) fn thumb(
    view: gpui::Bounds<gpui::Pixels>,
    offset: f32,
    max: f32,
    scrollbar: Scrollbar,
    ui_scale: f32,
) -> Option<(gpui::Bounds<gpui::Pixels>, gpui::Bounds<gpui::Pixels>)> {
    let shown = f32::from(view.size.height);
    let min_length = MIN_THUMB_LENGTH * ui_scale;
    // Over the content a short view keeps half of itself for the track and half of that
    // for the thumb to move in: it scrolls wherever the content overflows.
    let (width, ends, min_length) = match scrollbar {
        Scrollbar::Hidden => return None,
        Scrollbar::Gutter(width) => (width, 0.0, min_length),
        Scrollbar::Over => {
            let ends = (OVER_ENDS * ui_scale).min(shown / 4.0);
            (
                (THUMB_WIDTH + 2.0 * OVER_SIDE) * ui_scale,
                ends,
                min_length.min((shown - 2.0 * ends) / 2.0),
            )
        }
    };
    let height = shown - 2.0 * ends;
    if max <= 0.0 || height <= 0.0 || width <= 0.0 {
        return None;
    }
    let length = (height * shown / (shown + max)).max(min_length).min(height);
    let start = offset.clamp(0.0, max) / max * (height - length);
    let track = gpui::Bounds::new(
        gpui::point(view.right() - gpui::px(width), view.top() + gpui::px(ends)),
        gpui::size(gpui::px(width), gpui::px(height)),
    );
    let inset = (width - THUMB_WIDTH * ui_scale).max(0.0) / 2.0;
    let thumb = gpui::Bounds::new(
        gpui::point(
            track.left() + gpui::px(inset),
            track.top() + gpui::px(start),
        ),
        gpui::size(gpui::px(width - 2.0 * inset), gpui::px(length)),
    );
    Some((track, thumb))
}

/// How far down a container is scrolled and can be, in window points: `(offset, max)`.
/// Exactly +0.0 at the top.
pub(crate) fn position(handle: &gpui::ScrollHandle) -> (f32, f32) {
    let offset = -f32::from(handle.offset().y);
    let max = f32::from(handle.max_offset().y);
    (
        if offset > 0.0 { offset } else { 0.0 },
        if max > 0.0 { max } else { 0.0 },
    )
}

/// The hitboxes of a container's content: those inserted between `before` and `after`, two
/// children of the container around it. A scrollbar drawn over the content covers them.
#[derive(Clone, Default)]
pub(crate) struct Content(Rc<[Cell<Option<gpui::HitboxId>>; 2]>);

impl Content {
    pub(crate) fn before(&self) -> gpui::AnyElement {
        self.mark(0)
    }

    pub(crate) fn after(&self) -> gpui::AnyElement {
        self.mark(1)
    }

    fn mark(&self, end: usize) -> gpui::AnyElement {
        use gpui::{IntoElement, Styled};

        let marks = self.0.clone();
        gpui::canvas(
            move |_bounds, window, _cx| marks[end].set(Some(window.insert_hitbox_mark())),
            |_bounds, _prepaint, _window, _cx| {},
        )
        .absolute()
        .size_0()
        .into_any_element()
    }

    /// How a hitbox over the content behaves, once both marks are in this frame.
    fn cover(&self) -> gpui::HitboxBehavior {
        match (self.0[0].get(), self.0[1].get()) {
            (Some(first), Some(last)) => gpui::HitboxBehavior::Cover { first, last },
            _ => gpui::HitboxBehavior::Normal,
        }
    }
}

/// What the container's last child (drawn over its content) does: report its offset to
/// `phx-scroll`, and draw and drive the scrollbar.
pub(crate) struct Overlay {
    pub(crate) state: SharedScroll,
    /// What scrolls sideways on its own around the content (`view`).
    pub(crate) columns: Option<gpui::ScrollHandle>,
    pub(crate) event: Option<String>,
    pub(crate) scrollbar: Scrollbar,
    /// What a scrollbar over the content covers.
    pub(crate) content: Option<Content>,
    pub(crate) runtime: SharedRuntime,
    pub(crate) window_id: u64,
}

struct Bar {
    track: gpui::Bounds<gpui::Pixels>,
    thumb: gpui::Bounds<gpui::Pixels>,
    hitbox: gpui::Hitbox,
    max: f32,
    colors: BarColors,
    /// Drawn over content, which may have a pointer of its own there.
    over: bool,
}

struct BarColors {
    track: gpui::Hsla,
    thumb: gpui::Hsla,
    /// The thumb under the pointer, or held.
    active: gpui::Hsla,
}

impl BarColors {
    /// The theme's scrollbar colours over content; beside it the text's colour, faint,
    /// unless the application gives a `scrollbar_thumb` of its own.
    fn of(scrollbar: Scrollbar, window: &gpui::Window, cx: &gpui::App) -> Self {
        #[cfg(feature = "components")]
        {
            use gpui_component::ActiveTheme;

            let given = crate::theme_colors::AppColors::of(cx).scrollbar_thumb;
            if scrollbar == Scrollbar::Over || given {
                let theme = cx.theme();
                return Self {
                    track: theme.scrollbar,
                    thumb: theme.scrollbar_thumb,
                    active: theme.scrollbar_thumb_hover,
                };
            }
        }
        #[cfg(not(feature = "components"))]
        let _ = (scrollbar, cx);
        let text = window.text_style().color;
        Self {
            track: gpui::transparent_black(),
            thumb: text.opacity(0.25),
            active: text.opacity(0.45),
        }
    }
}

/// The scrollbar of a collection that scrolls through `rows` (and `columns`, see `view`),
/// over its content: its last child, once the rows are laid out.
#[cfg(feature = "components")]
pub(crate) fn collection_scrollbar(
    id: &str,
    rows: gpui::ScrollHandle,
    columns: Option<gpui::ScrollHandle>,
    content: Content,
    context: &mut super::ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    let state = state(id, context.window);
    state.borrow_mut().handle = rows;
    overlay(Overlay {
        state,
        columns,
        event: None,
        scrollbar: Scrollbar::Over,
        content: Some(content),
        runtime: context.runtime.clone(),
        window_id: context.window_id,
    })
}

pub(crate) fn overlay(overlay: Overlay) -> gpui::AnyElement {
    use gpui::{IntoElement, Styled};

    let Overlay {
        state,
        columns,
        event,
        scrollbar,
        content,
        runtime,
        window_id,
    } = overlay;
    let paint_state = state.clone();
    gpui::canvas(
        move |_bounds, window, cx| {
            let ui_scale = runtime.ui_scale();
            let (view, offset, max) = {
                let mut scroll = state.borrow_mut();
                // Revealed by now if the element was there to reveal.
                scroll.reveal = None;
                scroll.report.event = event.clone();
                let (offset, max) = position(&scroll.handle);
                (view(&scroll.handle, columns.as_ref()), offset, max)
            };
            if let Some(event) = &event {
                let points = |value: f32| f64::from(value / ui_scale);
                let geometry = ScrollGeometry {
                    offset_y: points(offset),
                    max_offset_y: points(max),
                    viewport_height: points(f32::from(view.size.height)),
                    content_height: points(f32::from(view.size.height) + max),
                };
                report(&state, geometry, &runtime, window_id, event, cx);
            }
            // Overflow began or ended: lay the gutter out again.
            if let Scrollbar::Gutter(width) = scrollbar {
                if (width > 0.0) != (max > 0.0) {
                    redraw_after_frame(window, cx);
                }
            }
            let (track, thumb) = thumb(view, offset, max, scrollbar, ui_scale)?;
            let over = scrollbar == Scrollbar::Over;
            // The pointer on a strip over the content is on nothing in the content, but
            // still on the container and what is around it.
            let behavior = content.as_ref().map(Content::cover).unwrap_or_default();
            let hitbox = window.insert_hitbox(track, behavior);
            Some(Bar {
                track,
                thumb,
                hitbox,
                max,
                colors: BarColors::of(scrollbar, window, cx),
                over,
            })
        },
        move |_bounds, bar, window, _cx| {
            if let Some(bar) = bar {
                paint_bar(paint_state.clone(), bar, window);
            }
        },
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

/// Draws the window again once this frame is done: a refresh while it is drawn does
/// nothing.
fn redraw_after_frame(window: &mut gpui::Window, cx: &mut gpui::App) {
    window.defer(cx, |window, _cx| window.refresh());
}

/// Sends `geometry` to `event` now, or when the report interval since the last one ends
/// to the `phx-scroll` the container has then, if it is still there.
fn report(
    state: &SharedScroll,
    geometry: ScrollGeometry,
    runtime: &SharedRuntime,
    window_id: u64,
    event: &str,
    cx: &mut gpui::App,
) {
    let mut scroll = state.borrow_mut();
    let report = &mut scroll.report;
    if report.timer || report.sent.as_ref() == Some(&geometry) {
        report.latest = Some(geometry);
        return;
    }
    let executor = cx.background_executor().clone();
    let now = executor.now();
    let wait = report
        .sent_at
        .map(|at| REPORT_INTERVAL.saturating_sub(now.saturating_duration_since(at)))
        .unwrap_or_default();
    if wait.is_zero() {
        report.sent = Some(geometry.clone());
        report.latest = Some(geometry.clone());
        report.sent_at = Some(now);
        drop(scroll);
        emit(runtime, window_id, event, geometry);
        return;
    }
    report.latest = Some(geometry);
    report.timer = true;
    drop(scroll);
    // Weak: the container's state goes with the first frame drawn without it.
    let state = Rc::downgrade(state);
    let runtime = runtime.clone();
    cx.spawn(async move |_cx| {
        executor.timer(wait).await;
        let Some(state) = state.upgrade() else {
            return;
        };
        let mut scroll = state.borrow_mut();
        let report = &mut scroll.report;
        report.timer = false;
        if report.latest != report.sent {
            report.sent = report.latest.clone();
            report.sent_at = Some(executor.now());
            if let (Some(event), Some(geometry)) = (report.event.clone(), report.sent.clone()) {
                drop(scroll);
                emit(&runtime, window_id, &event, geometry);
            }
        }
    })
    .detach();
}

fn emit(runtime: &SharedRuntime, window_id: u64, event: &str, value: ScrollGeometry) {
    let _ = push_event(
        runtime,
        NativeEvent::Scroll {
            window_id,
            event: event.to_string(),
            value,
        },
    );
}

/// Scrolls to `top` points down, within the content; whether the offset changed.
fn scroll_to(handle: &gpui::ScrollHandle, top: f32) -> bool {
    let (offset, max) = position(handle);
    let top = top.clamp(0.0, max);
    if (offset - top).abs() < 0.01 {
        return false;
    }
    let mut point = handle.offset();
    point.y = gpui::px(-top);
    handle.set_offset(point);
    true
}

/// The thumb, and the pointer on the track (the gutter, or the strip the thumb moves in):
/// a press on the thumb holds it and moving drags it (anywhere in the window until the
/// release); a press above or below it pages that way.
fn paint_bar(state: SharedScroll, bar: Bar, window: &mut gpui::Window) {
    let Bar {
        track,
        thumb,
        hitbox,
        max,
        colors,
        over,
    } = bar;
    let active = {
        let scroll = state.borrow();
        scroll.hovered || scroll.grab.is_some()
    };
    let fill = if active { colors.active } else { colors.thumb };
    let radius = thumb.size.width.min(thumb.size.height) / 2.0;
    if over {
        window.set_cursor_style(gpui::CursorStyle::Arrow, &hitbox);
    }
    window.paint_quad(gpui::fill(track, colors.track));
    window.paint_quad(gpui::fill(thumb, fill).corner_radii(radius));

    let travel = f32::from(track.size.height - thumb.size.height);
    let start = f32::from(thumb.top() - track.top());
    let length = f32::from(thumb.size.height);

    let down_state = state.clone();
    let down_hitbox = hitbox.clone();
    window.on_mouse_event(move |event: &gpui::MouseDownEvent, phase, window, cx| {
        if !phase.bubble()
            || event.button != gpui::MouseButton::Left
            || !down_hitbox.is_hovered(window)
        {
            return;
        }
        let y = f32::from(event.position.y - track.top());
        let mut scroll = down_state.borrow_mut();
        if (start..=start + length).contains(&y) {
            scroll.grab = Some(y - start);
        } else {
            let (offset, _max) = position(&scroll.handle);
            let height = f32::from(track.size.height);
            let page = (height * 0.8).max(height - 40.0);
            scroll_to(
                &scroll.handle,
                offset + if y < start { -page } else { page },
            );
        }
        window.prevent_default();
        window.refresh();
        cx.stop_propagation();
    });

    let move_state = state.clone();
    window.on_mouse_event(move |event: &gpui::MouseMoveEvent, phase, window, cx| {
        if !phase.capture() {
            return;
        }
        let mut scroll = move_state.borrow_mut();
        let hovered = hitbox.is_hovered(window) && thumb.contains(&event.position);
        let changed = std::mem::replace(&mut scroll.hovered, hovered) != hovered;
        if let Some(grab) = scroll.grab {
            if !event.dragging() {
                scroll.grab = None;
                window.refresh();
                return;
            }
            let y = f32::from(event.position.y - track.top()) - grab;
            let top = if travel > 0.0 {
                (y / travel).clamp(0.0, 1.0) * max
            } else {
                0.0
            };
            scroll_to(&scroll.handle, top);
            window.refresh();
            cx.stop_propagation();
        } else if changed {
            window.refresh();
        }
    });

    window.on_mouse_event(move |event: &gpui::MouseUpEvent, phase, window, cx| {
        if phase.capture()
            && event.button == gpui::MouseButton::Left
            && state.borrow_mut().grab.take().is_some()
        {
            window.refresh();
            cx.stop_propagation();
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn view(height: f32) -> gpui::Bounds<gpui::Pixels> {
        gpui::Bounds::new(
            gpui::point(gpui::px(10.), gpui::px(20.)),
            gpui::size(gpui::px(200.), gpui::px(height)),
        )
    }

    #[test]
    fn the_rest_offset_is_positive_zero() {
        let handle = gpui::ScrollHandle::new();
        handle.set_offset(gpui::point(gpui::px(0.), gpui::px(-0.)));
        let (offset, max) = position(&handle);
        assert!(offset == 0.0 && offset.is_sign_positive());
        assert!(max == 0.0 && max.is_sign_positive());
    }

    #[test]
    fn the_thumb_spans_the_gutter_in_proportion_to_the_view() {
        // 100 of 400 points show: a quarter of the track, at the top and then the bottom.
        let gutter = Scrollbar::Gutter(10.);
        let (track, top) = thumb(view(100.), 0., 300., gutter, 1.).unwrap();
        assert_eq!(track.left(), gpui::px(200.));
        assert_eq!(top.size.height, gpui::px(25.));
        assert_eq!(top.top(), gpui::px(20.));
        let (_track, bottom) = thumb(view(100.), 300., 300., gutter, 1.).unwrap();
        assert_eq!(bottom.bottom(), gpui::px(120.));
        // Long content keeps a thumb that can be grabbed.
        let (_track, short) = thumb(view(100.), 0., 100_000., gutter, 1.).unwrap();
        assert_eq!(short.size.height, gpui::px(MIN_THUMB_LENGTH));
        assert!(thumb(view(100.), 0., 0., gutter, 1.).is_none());
        assert!(thumb(view(100.), 0., 300., Scrollbar::Hidden, 1.).is_none());
    }

    #[test]
    fn a_thumb_over_the_content_keeps_off_the_view_edges() {
        // 100 of 400 points show, at twice the size: 6 wide, 4 from the side, 6 from the ends.
        for scale in [1., 2.] {
            let size = 100. * scale;
            let at = |offset| {
                thumb(view(size), offset, 3. * size, Scrollbar::Over, scale)
                    .unwrap()
                    .1
            };
            let top = at(0.);
            assert_eq!(top.right(), gpui::px(210. - 4. * scale));
            assert_eq!(top.size.width, gpui::px(6. * scale));
            assert_eq!(top.top(), gpui::px(20. + 6. * scale));
            assert_eq!(top.size.height, gpui::px(22. * scale));
            assert_eq!(at(3. * size).bottom(), gpui::px(20. + size - 6. * scale));
        }
    }

    #[test]
    fn a_thumb_over_the_content_always_has_somewhere_to_go() {
        for scale in [0.5, 1., 1.25, 2.] {
            // From a sliver to a tall view, in template points, hardly or far overflowing.
            for points in (1..=60).chain([100, 600]) {
                let size = points as f32 * scale;
                for max in [0.5 * scale, size, 1000. * size] {
                    let at = |offset| thumb(view(size), offset, max, Scrollbar::Over, scale);
                    let (track, top) = at(0.).expect("content overflows");
                    let (_track, bottom) = at(max).expect("content overflows");
                    let what = format!("{points} points at {scale}, {max} over");
                    assert!(top.size.height > gpui::px(0.), "{what}");
                    assert!(top.top() < bottom.top(), "{what}");
                    assert!(track.top() >= gpui::px(20.), "{what}");
                    assert!(
                        f32::from(bottom.bottom()) <= 20. + size + 0.001,
                        "{what}: {bottom:?}"
                    );
                }
            }
        }
        // The usual distance from the ends as long as half the view is left to the track.
        let (_track, thumb) = thumb(view(24.), 0., 300., Scrollbar::Over, 1.).unwrap();
        assert_eq!(thumb.top(), gpui::px(26.));
    }
}
