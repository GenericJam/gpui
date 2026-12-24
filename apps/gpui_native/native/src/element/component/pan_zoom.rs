//! `UI.pan_zoom`: a controlled viewport that shows one content element (a scanned page, an
//! image, a diagram) fitted to its bounds, and lets the user pan it (wheel, trackpad,
//! dragging) and zoom it around the pointer (pinch, Ctrl/Cmd + wheel, double-click toggling
//! between the fitted view and actual size).
//!
//! The view is `[pan_x, pan_y, scale]`: `scale` magnifies the fitted content (1 is fitted)
//! and the pan moves the content's centre from where fitting puts it, in template points.
//! It is the view's (`pan_x`/`pan_y`/`scale` attributes); every change is sent as
//! `phx-change` with `[pan_x, pan_y, scale, zoom]`, `zoom` being the content's size on
//! screen against its own (`content_width`/`content_height`): 1 is actual size.
use super::apply_component_styles;
use crate::element::controlled::ControlledBinding;
use crate::{
    gpui, push_event_sequenced, ElementRenderContext, EventValue, InputKind, NativeEvent,
    PanZoomComponentNode, SharedRuntime,
};
use std::{cell::RefCell, rc::Rc};

/// How far a press moves before it is a drag (window points).
const DRAG_SLOP: f64 = 4.0;

/// Where the content is shown, in template points and relative to the fitted view.
#[derive(Clone, Copy, Debug, PartialEq)]
struct View {
    x: f64,
    y: f64,
    scale: f64,
}

const FITTED: View = View {
    x: 0.0,
    y: 0.0,
    scale: 1.0,
};

impl View {
    /// Magnifies by `factor` (clamped to `min..=max`), keeping the content point under
    /// `pointer` (template points from the fitted content's centre) where it is.
    fn zoom(&mut self, factor: f64, pointer: [f64; 2], min: f64, max: f64) {
        if !factor.is_finite() || factor <= 0.0 {
            return;
        }
        let scale = (self.scale * factor).clamp(min, max);
        let ratio = scale / self.scale;
        self.x = pointer[0] - (pointer[0] - self.x) * ratio;
        self.y = pointer[1] - (pointer[1] - self.y) * ratio;
        self.scale = scale;
    }
}

/// What "fitted" means (`fit`).
#[derive(Clone, Copy, Debug, PartialEq)]
enum Fit {
    /// The whole content, as large as fits.
    Contain,
    /// As `Contain`, but never larger than actual size.
    ScaleDown,
    /// The content's width fills the viewport; a taller content starts at its top.
    Width,
    /// Actual size.
    None,
}

impl Fit {
    fn parse(name: Option<&str>) -> Self {
        match name {
            Some("scale_down") => Self::ScaleDown,
            Some("width") => Self::Width,
            Some("none") => Self::None,
            _ => Self::Contain,
        }
    }
}

/// The geometry the view is applied to, in template points.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Frame {
    /// The viewport's size.
    viewport: [f64; 2],
    /// The content's own size.
    content: [f64; 2],
    fit: Fit,
    /// Kept free around the fitted content.
    padding: f64,
}

impl Frame {
    /// The fitted content's zoom: its size on screen against its own.
    fn fitted_zoom(&self) -> f64 {
        let room = |axis: usize| (self.viewport[axis] - 2.0 * self.padding).max(1.0);
        let width = room(0) / self.content[0];
        let height = room(1) / self.content[1];
        match self.fit {
            Fit::Contain => width.min(height),
            Fit::ScaleDown => width.min(height).min(1.0),
            Fit::Width => width,
            Fit::None => 1.0,
        }
    }

    /// Where the fitted content's centre is, from the viewport's top-left: the middle on
    /// an axis it fits, else where its start edge is at the padding (a page shown by its
    /// width starts at its top).
    fn anchor(&self) -> [f64; 2] {
        let zoom = self.fitted_zoom();
        let at = |axis: usize| {
            let size = self.content[axis] * zoom;
            if size <= self.viewport[axis] - 2.0 * self.padding {
                self.viewport[axis] / 2.0
            } else {
                self.padding + size / 2.0
            }
        };
        [at(0), at(1)]
    }

    /// `view`'s content `[x, y, width, height]` from the viewport's top-left.
    fn place(&self, view: View) -> [f64; 4] {
        let zoom = self.fitted_zoom() * view.scale;
        let [ax, ay] = self.anchor();
        let width = self.content[0] * zoom;
        let height = self.content[1] * zoom;
        [
            ax + view.x - width / 2.0,
            ay + view.y - height / 2.0,
            width,
            height,
        ]
    }

    /// `point` (template points from the viewport's top-left) as `View::zoom` takes it.
    fn pointer(&self, point: [f64; 2]) -> [f64; 2] {
        let [ax, ay] = self.anchor();
        [point[0] - ax, point[1] - ay]
    }

    /// What a double-click does to `view`: from the fitted view, zoom to actual size
    /// around `pointer` (to twice the size when it shows that large or larger already);
    /// from any other view, back to the fitted one. Both stay within `min..=max`: with
    /// limits that leave out the fitted scale, the nearest of them stands for it.
    fn toggle(&self, view: View, pointer: [f64; 2], min: f64, max: f64) -> View {
        let home = View {
            scale: FITTED.scale.clamp(min, max),
            ..FITTED
        };
        if view != home {
            return home;
        }
        let shown = self.fitted_zoom() * home.scale;
        let factor = if shown < 0.999 { 1.0 / shown } else { 2.0 };
        let mut zoomed = view;
        zoomed.zoom(factor, self.pointer(pointer), min, max);
        zoomed
    }
}

struct Drag {
    point: gpui::Point<gpui::Pixels>,
    moved: bool,
}

struct State {
    view: View,
    binding: ControlledBinding<View>,
    /// The viewport's bounds in the last frame (window points).
    bounds: gpui::Bounds<gpui::Pixels>,
    content: [f64; 2],
    fit: Fit,
    padding: f64,
    min: f64,
    max: f64,
    /// Window points per template point.
    ui_scale: f64,
    drag: Option<Drag>,
    /// The view a pinch started from: a cancelled pinch goes back to it.
    pinch_start: Option<View>,
}

impl State {
    fn frame(&self) -> Frame {
        Frame {
            viewport: [
                f64::from(f32::from(self.bounds.size.width)) / self.ui_scale,
                f64::from(f32::from(self.bounds.size.height)) / self.ui_scale,
            ],
            content: self.content,
            fit: self.fit,
            padding: self.padding,
        }
    }

    /// A window position in template points from the viewport's top-left.
    fn local(&self, position: gpui::Point<gpui::Pixels>) -> [f64; 2] {
        let delta = position - self.bounds.origin;
        [
            f64::from(f32::from(delta.x)) / self.ui_scale,
            f64::from(f32::from(delta.y)) / self.ui_scale,
        ]
    }

    fn zoom_at(&mut self, factor: f64, position: gpui::Point<gpui::Pixels>) {
        let pointer = self.frame().pointer(self.local(position));
        self.view.zoom(factor, pointer, self.min, self.max);
    }

    fn pan(&mut self, delta: gpui::Point<gpui::Pixels>) {
        self.view.x += f64::from(f32::from(delta.x)) / self.ui_scale;
        self.view.y += f64::from(f32::from(delta.y)) / self.ui_scale;
    }

    /// `[pan_x, pan_y, scale, zoom]`, as `phx-change` sends it.
    fn reported(&self) -> Vec<f64> {
        let zoom = self.frame().fitted_zoom() * self.view.scale;
        vec![self.view.x, self.view.y, self.view.scale, zoom]
    }
}

pub(crate) struct ComponentPanZoom {
    state: Rc<RefCell<State>>,
}

#[derive(Clone)]
struct Controller {
    state: Rc<RefCell<State>>,
    runtime: SharedRuntime,
    window_id: u64,
    root: gpui::EntityId,
}

impl Controller {
    /// Sends the view when it differs from `before`, and draws it.
    fn changed(&self, before: View, cx: &mut gpui::App) {
        let mut state = self.state.borrow_mut();
        if state.view == before {
            return;
        }
        if let Some(event) = state.binding.event.clone() {
            let sequence = push_event_sequenced(
                &self.runtime,
                NativeEvent::Input {
                    kind: InputKind::Change,
                    window_id: self.window_id,
                    event,
                    value: Some(EventValue::Numbers(state.reported())),
                    masked: false,
                },
            );
            if let Ok(sequence) = sequence {
                let view = state.view;
                state.binding.push_pending(view, sequence);
            }
        }
        cx.notify(self.root);
    }

    fn wheel(&self, event: &gpui::ScrollWheelEvent, window: &gpui::Window, cx: &mut gpui::App) {
        let mut state = self.state.borrow_mut();
        let before = state.view;
        let delta = event.delta.pixel_delta(window.line_height());
        if event.modifiers.control || event.modifiers.platform {
            // A trackpad pinch some platforms send as Ctrl + wheel while a native pinch
            // runs: the pinch zooms.
            if state.pinch_start.is_none() {
                let turn = f64::from(f32::from(delta.y)).clamp(-20.0, 20.0);
                state.zoom_at((turn / 100.0).exp(), event.position);
            }
        } else {
            state.pan(delta);
        }
        drop(state);
        self.changed(before, cx);
        cx.stop_propagation();
    }

    fn pinch(&self, event: &gpui::PinchEvent, cx: &mut gpui::App) {
        let mut state = self.state.borrow_mut();
        let before = state.view;
        match event.phase {
            gpui::TouchPhase::Cancelled => {
                if let Some(start) = state.pinch_start.take() {
                    state.view = start;
                }
            }
            gpui::TouchPhase::Ended => state.pinch_start = None,
            gpui::TouchPhase::Started | gpui::TouchPhase::Moved => {
                if state.pinch_start.is_none() {
                    state.pinch_start = Some(before);
                }
                state.zoom_at(1.0 + f64::from(event.delta), event.position);
            }
        }
        drop(state);
        self.changed(before, cx);
        cx.stop_propagation();
    }

    fn down(&self, event: &gpui::MouseDownEvent, cx: &mut gpui::App) {
        let mut state = self.state.borrow_mut();
        let before = state.view;
        state.drag = Some(Drag {
            point: event.position,
            moved: false,
        });
        if event.click_count == 2 {
            let pointer = state.local(event.position);
            state.view = state
                .frame()
                .toggle(state.view, pointer, state.min, state.max);
        }
        drop(state);
        self.changed(before, cx);
        cx.stop_propagation();
    }

    fn movement(&self, event: &gpui::MouseMoveEvent, cx: &mut gpui::App) {
        let mut state = self.state.borrow_mut();
        let Some(drag) = &state.drag else {
            return;
        };
        if event.pressed_button != Some(gpui::MouseButton::Left) {
            state.drag = None;
            return;
        }
        let delta = event.position - drag.point;
        let distance = f64::from(f32::from(delta.x)).hypot(f64::from(f32::from(delta.y)));
        if !drag.moved && distance < DRAG_SLOP {
            return;
        }
        let before = state.view;
        state.drag = Some(Drag {
            point: event.position,
            moved: true,
        });
        state.pan(delta);
        drop(state);
        self.changed(before, cx);
        cx.stop_propagation();
    }

    fn up(&self) {
        self.state.borrow_mut().drag = None;
    }
}

pub(crate) fn render(
    element_id: usize,
    node: PanZoomComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{
        canvas, div, px, InteractiveElement, IntoElement, MouseButton, ParentElement,
        StatefulInteractiveElement, Styled,
    };

    // `UI.pan_zoom` checks these; a tree that skipped it draws an empty viewport.
    let valid = [node.content_width, node.content_height, node.min_scale]
        .iter()
        .all(|value| value.is_finite() && *value > 0.0)
        && node.max_scale.is_finite()
        && node.min_scale <= node.scale
        && node.scale <= node.max_scale
        && node.pan_x.is_finite()
        && node.pan_y.is_finite();
    if !valid {
        return apply_component_styles(gpui::div(), node.style).into_any_element();
    }
    let value = View {
        x: node.pan_x,
        y: node.pan_y,
        scale: node.scale,
    };
    let ui_scale = f64::from(context.runtime.ui_scale());
    if context.components.pan_zoom_mut(&node.id).is_none() {
        let bounds = gpui::Bounds::new(gpui::Point::default(), context.window.viewport_size());
        let state = State {
            view: value,
            binding: ControlledBinding::new(node.change.clone(), value),
            bounds,
            content: [node.content_width, node.content_height],
            fit: Fit::Contain,
            padding: 0.0,
            min: node.min_scale,
            max: node.max_scale,
            ui_scale,
            drag: None,
            pinch_start: None,
        };
        context.components.insert_pan_zoom(
            &node.id,
            ComponentPanZoom {
                state: Rc::new(RefCell::new(state)),
            },
        );
    }
    let state = context
        .components
        .pan_zoom_mut(&node.id)
        .expect("pan/zoom state exists")
        .state
        .clone();
    {
        let mut state = state.borrow_mut();
        state.binding.event = node.change.clone();
        state.content = [node.content_width, node.content_height];
        state.fit = Fit::parse(node.fit.as_deref());
        state.padding = node.fit_padding.max(0.0);
        state.min = node.min_scale;
        state.max = node.max_scale;
        state.ui_scale = ui_scale;
        if state.binding.reconcile(&value, context.acknowledged_events) {
            // The view's own value: a gesture under way doesn't survive it.
            if state.view != value {
                state.drag = None;
                state.pinch_start = None;
            }
            state.view = value;
        }
    }
    let control = Controller {
        state: state.clone(),
        runtime: context.runtime.clone(),
        window_id: context.window_id,
        root: context.cx.entity_id(),
    };

    let (placed, reported) = {
        let state = state.borrow();
        (state.frame().place(state.view), state.reported())
    };
    let zoom_percent = format!("{}%", (reported[3] * 100.0).round());

    // Recorded before its content, as a container is: the content is drawn over it.
    let inspected = context.runtime.inspector.enabled().then(|| {
        crate::inspect::element_observer(
            crate::inspect::InspectMeta {
                id: Some(node.id.clone()),
                features: vec!["pan_zoom".to_string()],
                role: Some("group".to_string()),
                value: Some(zoom_percent.clone()),
                pan_zoom: Some(reported.clone()),
                ..crate::inspect::InspectMeta::leaf(
                    element_id,
                    "ui_pan_zoom",
                    Some(node.label.clone()),
                    None,
                )
            },
            context.runtime.clone(),
            context.window_id,
        )
    });

    let observer = control.clone();
    let capture = control.clone();
    let watched = canvas(
        move |bounds, _window, cx| {
            let mut state = observer.state.borrow_mut();
            let resized = state.bounds.size != bounds.size;
            state.bounds = bounds;
            if resized {
                cx.notify(observer.root);
            }
        },
        move |_bounds, _prepaint, window, _cx| {
            // A drag goes on wherever the pointer goes until the button is released.
            let moving = capture.clone();
            window.on_mouse_event(move |event: &gpui::MouseMoveEvent, phase, _window, cx| {
                if phase.capture() {
                    moving.movement(event, cx);
                }
            });
            let releasing = capture.clone();
            window.on_mouse_event(move |event: &gpui::MouseUpEvent, phase, _window, _cx| {
                if phase.capture() && event.button == MouseButton::Left {
                    releasing.up();
                }
            });
        },
    )
    .absolute()
    .size_full();

    let children = node
        .children
        .into_iter()
        .map(|child| child.render(context))
        .collect::<Vec<_>>();
    let points = |value: f64| px((value * ui_scale) as f32);
    let content = div()
        .absolute()
        .left(points(placed[0]))
        .top(points(placed[1]))
        .w(points(placed[2]))
        .h(points(placed[3]))
        .children(children);

    let (down, wheel, pinch) = (control.clone(), control.clone(), control);
    let selector = node.id.clone();
    apply_component_styles(div().relative().size_full().overflow_hidden(), node.style)
        .id(node.id)
        .debug_selector(|| selector)
        .role(gpui::Role::Group)
        .aria_label(node.label)
        .aria_value(zoom_percent)
        .on_mouse_down(MouseButton::Left, move |event, _window, cx| {
            down.down(event, cx)
        })
        .on_scroll_wheel(move |event, window, cx| wheel.wheel(event, window, cx))
        .on_pinch(move |event, _window, cx| pinch.pinch(event, cx))
        .children(inspected)
        .child(watched)
        .child(content)
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(fit: Fit) -> Frame {
        Frame {
            viewport: [400.0, 200.0],
            content: [800.0, 800.0],
            fit,
            padding: 0.0,
        }
    }

    #[test]
    fn zooming_keeps_the_content_point_under_the_pointer() {
        let mut view = View {
            x: 30.0,
            y: -10.0,
            scale: 1.0,
        };
        let under = |view: View| [(100.0 - view.x) / view.scale, (50.0 - view.y) / view.scale];
        let before = under(view);
        view.zoom(2.0, [100.0, 50.0], 0.25, 10.0);
        assert_eq!(
            view,
            View {
                x: -40.0,
                y: -70.0,
                scale: 2.0
            }
        );
        assert_eq!(under(view), before);
    }

    #[test]
    fn zoom_is_clamped_and_ignores_factors_that_are_no_magnification() {
        let mut view = FITTED;
        view.zoom(100.0, [20.0, 30.0], 0.25, 10.0);
        assert_eq!(
            view,
            View {
                x: -180.0,
                y: -270.0,
                scale: 10.0
            }
        );
        view.zoom(0.0001, [20.0, 30.0], 0.25, 10.0);
        assert_eq!(view.scale, 0.25);
        let before = view;
        view.zoom(f64::NAN, [0.0, 0.0], 0.25, 10.0);
        view.zoom(-1.0, [0.0, 0.0], 0.25, 10.0);
        assert_eq!(view, before);
    }

    #[test]
    fn fit_modes_size_and_place_the_fitted_content() {
        // A square page in a wide viewport: contained, it is as tall as the viewport and
        // centred.
        assert_eq!(
            frame(Fit::Contain).place(FITTED),
            [100.0, 0.0, 200.0, 200.0]
        );
        // By its width it overflows downwards and starts at its top.
        assert_eq!(frame(Fit::Width).place(FITTED), [0.0, 0.0, 400.0, 400.0]);
        // At actual size it starts at its top-left on both axes.
        assert_eq!(frame(Fit::None).place(FITTED), [0.0, 0.0, 800.0, 800.0]);
        // Scaled down only: a small content keeps its size and is centred.
        let small = Frame {
            content: [100.0, 50.0],
            ..frame(Fit::ScaleDown)
        };
        assert_eq!(small.place(FITTED), [150.0, 75.0, 100.0, 50.0]);
        // Padding is kept free around the fitted content.
        let padded = Frame {
            padding: 20.0,
            ..frame(Fit::Contain)
        };
        assert_eq!(padded.place(FITTED), [120.0, 20.0, 160.0, 160.0]);
    }

    #[test]
    fn double_click_toggles_between_the_fitted_view_and_actual_size() {
        let frame = frame(Fit::Contain);
        // Fitted at a quarter of its size, a double-click at the viewport's centre shows
        // the content at actual size around it.
        let zoomed = frame.toggle(FITTED, [200.0, 100.0], 0.25, 10.0);
        assert_eq!(
            zoomed,
            View {
                x: 0.0,
                y: 0.0,
                scale: 4.0
            }
        );
        assert_eq!(frame.fitted_zoom() * zoomed.scale, 1.0);
        assert_eq!(frame.toggle(zoomed, [10.0, 10.0], 0.25, 10.0), FITTED);
        // Zooming is still clamped to the largest scale.
        assert_eq!(frame.toggle(FITTED, [200.0, 100.0], 0.25, 3.0).scale, 3.0);
        // Content fitting shows at actual size or larger doubles instead.
        let actual = Frame {
            fit: Fit::None,
            ..frame
        };
        assert_eq!(actual.toggle(FITTED, [0.0, 0.0], 0.25, 10.0).scale, 2.0);
        // Limits that leave out the fitted scale: the nearest limit is home, and from
        // there it zooms to actual size, still within them.
        let at_least_two = View {
            scale: 2.0,
            ..FITTED
        };
        assert_eq!(frame.toggle(zoomed, [10.0, 10.0], 2.0, 10.0), at_least_two);
        let actual_size = frame.toggle(at_least_two, [200.0, 100.0], 2.0, 10.0);
        assert_eq!(actual_size.scale, 4.0);
        assert_eq!(frame.toggle(actual_size, [0.0, 0.0], 0.1, 0.5).scale, 0.5);
        assert_eq!(
            frame.toggle(FITTED, [200.0, 100.0], 0.1, 0.5).scale,
            0.5,
            "below the fitted scale, home is the largest"
        );
    }
}
