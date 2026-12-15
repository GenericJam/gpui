//! Live inspection of running windows (`GPUI.Inspector`): where each identified element
//! was laid out in the last complete frame, and real pointer and key input dispatched
//! into a window as the platform would, independent of which window has focus.
//!
//! Layout recording is off until the first `inspect_layout` (or `GPUI_INSPECT=1`), so a
//! window that nobody inspects pays nothing. While on, every container with a stable `id`
//! records its bounds, paint order and interactive features each frame; a frame's layout
//! is published when its last element has been prepainted.

use crate::*;
use std::sync::atomic::{AtomicBool, Ordering};

/// One identified element as laid out in a frame. Coordinates are window points (the
/// space pointer input uses), origin at the window content's top-left.
#[derive(Clone, Debug, NifMap)]
pub(crate) struct InspectElement {
    pub(crate) id: String,
    pub(crate) tag: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) width: f64,
    pub(crate) height: f64,
    /// Prepaint order in the frame: a later element is drawn over an earlier one.
    pub(crate) order: u32,
    /// Interactions the element handles: `click`, `drag_source`, `drop_target`,
    /// `pointer`, `focus`, `scroll`.
    pub(crate) features: Vec<String>,
    pub(crate) role: Option<String>,
    pub(crate) label: Option<String>,
}

/// What a container contributes to the layout, besides its bounds.
pub(crate) struct InspectMeta {
    pub(crate) id: String,
    pub(crate) tag: String,
    pub(crate) features: Vec<String>,
    pub(crate) role: Option<String>,
    pub(crate) label: Option<String>,
}

#[derive(Default)]
struct WindowLayout {
    building: Vec<InspectElement>,
    published: Vec<InspectElement>,
    frame: u64,
    viewport: (f64, f64),
}

pub(crate) struct Inspector {
    enabled: AtomicBool,
    windows: Mutex<HashMap<u64, WindowLayout>>,
}

/// A published layout: the frame number, the window's content size in points, and its
/// identified elements in paint order.
pub(crate) struct WindowSnapshot {
    pub(crate) frame: u64,
    pub(crate) viewport: (f64, f64),
    pub(crate) elements: Vec<InspectElement>,
}

impl Inspector {
    pub(crate) fn new() -> Self {
        Self {
            enabled: AtomicBool::new(std::env::var_os("GPUI_INSPECT").is_some_and(|v| v == "1")),
            windows: Mutex::new(HashMap::new()),
        }
    }

    pub(crate) fn enabled(&self) -> bool {
        self.enabled.load(Ordering::Acquire)
    }

    /// Turns recording on; true when it was off (the caller should request a frame).
    pub(crate) fn enable(&self) -> bool {
        !self.enabled.swap(true, Ordering::AcqRel)
    }

    fn begin_frame(&self, window_id: u64, viewport: (f64, f64)) {
        if let Ok(mut windows) = self.windows.lock() {
            let layout = windows.entry(window_id).or_default();
            layout.building.clear();
            layout.viewport = viewport;
        }
    }

    fn record(&self, window_id: u64, meta: &InspectMeta, bounds: gpui::Bounds<gpui::Pixels>) {
        if let Ok(mut windows) = self.windows.lock() {
            let layout = windows.entry(window_id).or_default();
            let order = layout.building.len() as u32;
            layout.building.push(InspectElement {
                id: meta.id.clone(),
                tag: meta.tag.clone(),
                x: f32::from(bounds.origin.x) as f64,
                y: f32::from(bounds.origin.y) as f64,
                width: f32::from(bounds.size.width) as f64,
                height: f32::from(bounds.size.height) as f64,
                order,
                features: meta.features.clone(),
                role: meta.role.clone(),
                label: meta.label.clone(),
            });
        }
    }

    fn end_frame(&self, window_id: u64) {
        if let Ok(mut windows) = self.windows.lock() {
            let layout = windows.entry(window_id).or_default();
            layout.published = std::mem::take(&mut layout.building);
            layout.frame += 1;
        }
    }

    pub(crate) fn snapshot(&self, window_id: u64) -> Option<WindowSnapshot> {
        let windows = self.windows.lock().ok()?;
        let layout = windows.get(&window_id)?;
        Some(WindowSnapshot {
            frame: layout.frame,
            viewport: layout.viewport,
            elements: layout.published.clone(),
        })
    }

    pub(crate) fn forget(&self, window_id: u64) {
        if let Ok(mut windows) = self.windows.lock() {
            windows.remove(&window_id);
        }
    }
}

/// An absolutely positioned, zero-paint child that records its parent's bounds.
pub(crate) fn element_observer(
    meta: InspectMeta,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::AnyElement {
    use gpui::IntoElement;

    gpui::canvas(
        move |bounds, _window, _cx| runtime.inspector.record(window_id, &meta, bounds),
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

/// Wraps a window's root so each frame's layout starts empty before the first element
/// is prepainted and is published after the last one.
pub(crate) fn frame_bracket(
    element: gpui::AnyElement,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement};

    if !runtime.inspector.enabled() {
        return element;
    }
    let begin_runtime = runtime.clone();
    let begin = gpui::canvas(
        move |_bounds, window, _cx| {
            let size = window.viewport_size();
            begin_runtime.inspector.begin_frame(
                window_id,
                (f32::from(size.width) as f64, f32::from(size.height) as f64),
            );
        },
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .size_full();
    let end = gpui::canvas(
        move |_bounds, _window, _cx| runtime.inspector.end_frame(window_id),
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .size_full();

    gpui::div()
        .relative()
        .size_full()
        .child(begin)
        .child(element)
        .child(end)
        .into_any_element()
}

/// Pointer or key input to dispatch into a window, in window points.
pub(crate) struct InjectedInput {
    pub(crate) kind: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) button: String,
    pub(crate) modifiers: Vec<String>,
    pub(crate) key: String,
    pub(crate) delta_x: f64,
    pub(crate) delta_y: f64,
}

fn mouse_button(name: &str) -> Option<gpui::MouseButton> {
    match name {
        "left" => Some(gpui::MouseButton::Left),
        "right" => Some(gpui::MouseButton::Right),
        "middle" => Some(gpui::MouseButton::Middle),
        _ => None,
    }
}

fn modifiers(names: &[String]) -> gpui::Modifiers {
    let mut modifiers = gpui::Modifiers::default();
    for name in names {
        match name.as_str() {
            "shift" => modifiers.shift = true,
            "alt" => modifiers.alt = true,
            "ctrl" => modifiers.control = true,
            "cmd" | "platform" => modifiers.platform = true,
            "primary" if cfg!(target_os = "macos") => modifiers.platform = true,
            "primary" => modifiers.control = true,
            _ => {}
        }
    }
    modifiers
}

/// The platform events `input` stands for (a key is a key down and a key up).
pub(crate) fn platform_inputs(input: &InjectedInput) -> Result<Vec<gpui::PlatformInput>, String> {
    let position = gpui::point(gpui::px(input.x as f32), gpui::px(input.y as f32));
    let held = modifiers(&input.modifiers);
    let button = mouse_button(&input.button);

    match input.kind.as_str() {
        "move" => Ok(vec![gpui::PlatformInput::MouseMove(gpui::MouseMoveEvent {
            position,
            pressed_button: button,
            modifiers: held,
        })]),
        "down" => Ok(vec![gpui::PlatformInput::MouseDown(gpui::MouseDownEvent {
            button: button.unwrap_or(gpui::MouseButton::Left),
            position,
            modifiers: held,
            click_count: 1,
            first_mouse: false,
        })]),
        "up" => Ok(vec![gpui::PlatformInput::MouseUp(gpui::MouseUpEvent {
            button: button.unwrap_or(gpui::MouseButton::Left),
            position,
            modifiers: held,
            click_count: 1,
        })]),
        "scroll" => Ok(vec![gpui::PlatformInput::ScrollWheel(
            gpui::ScrollWheelEvent {
                position,
                delta: gpui::ScrollDelta::Pixels(gpui::point(
                    gpui::px(input.delta_x as f32),
                    gpui::px(input.delta_y as f32),
                )),
                modifiers: held,
                touch_phase: gpui::TouchPhase::Moved,
            },
        )]),
        "key" if input.key.trim().is_empty() => Err("a key needs a keystroke".to_string()),
        "key" => {
            let keystroke = gpui::Keystroke::parse(&input.key)
                .map_err(|_| format!("invalid_keystroke: {}", input.key))?;
            Ok(vec![
                gpui::PlatformInput::KeyDown(gpui::KeyDownEvent {
                    keystroke: keystroke.clone(),
                    is_held: false,
                    prefer_character_input: false,
                }),
                gpui::PlatformInput::KeyUp(gpui::KeyUpEvent { keystroke }),
            ])
        }
        other => Err(format!("unknown_input_kind: {other}")),
    }
}

pub(crate) fn inspect_layout_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
) -> NifResult<Term<'a>> {
    let newly_enabled = runtime.state.inspector.enable();
    let snapshot = runtime.state.inspector.snapshot(window_id);
    let (frame, (width, height), elements) = match snapshot {
        Some(snapshot) => (snapshot.frame, snapshot.viewport, snapshot.elements),
        None => (0, (0.0, 0.0), Vec::new()),
    };
    let layout = InspectLayout {
        window_id,
        frame,
        newly_enabled,
        width,
        height,
        elements,
    };
    Ok((atoms::ok(), layout).encode(env))
}

#[derive(NifMap)]
struct InspectLayout {
    window_id: u64,
    frame: u64,
    newly_enabled: bool,
    width: f64,
    height: f64,
    elements: Vec<InspectElement>,
}

/// `names` is `[kind, button, key]` and `numbers` is `[x, y, delta_x, delta_y]` (the NIF
/// boundary takes them packed to keep its arity small).
pub(crate) fn inject_input_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
    names: Vec<String>,
    numbers: Vec<f64>,
    modifiers: Vec<String>,
) -> NifResult<Term<'a>> {
    let ([kind, button, key], [x, y, delta_x, delta_y]) = match (
        <[String; 3]>::try_from(names),
        <[f64; 4]>::try_from(numbers),
    ) {
        (Ok(names), Ok(numbers)) => (names, numbers),
        _ => return Err(rustler::Error::BadArg),
    };
    let input = InjectedInput {
        kind,
        x,
        y,
        button,
        modifiers,
        key,
        delta_x,
        delta_y,
    };
    let inputs = match platform_inputs(&input) {
        Ok(inputs) => inputs,
        Err(reason) => return Ok((atoms::error(), reason).encode(env)),
    };
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::Inject {
        runtime_id: runtime.id,
        window_id,
        inputs,
        reply,
    };

    encode_command_result(
        env,
        execute_window_command(&runtime, command, receiver).map(|()| atoms::ok()),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input(kind: &str, button: &str, key: &str, modifiers: &[&str]) -> InjectedInput {
        InjectedInput {
            kind: kind.into(),
            x: 10.0,
            y: 20.0,
            button: button.into(),
            modifiers: modifiers.iter().map(|m| m.to_string()).collect(),
            key: key.into(),
            delta_x: 0.0,
            delta_y: -40.0,
        }
    }

    #[test]
    fn a_move_while_dragging_holds_the_button_and_a_key_is_a_press_and_release() {
        let moves = platform_inputs(&input("move", "left", "", &[])).unwrap();
        let [gpui::PlatformInput::MouseMove(moved)] = &moves[..] else {
            panic!("a move is one mouse move");
        };
        assert_eq!(moved.pressed_button, Some(gpui::MouseButton::Left));
        assert_eq!(moved.position, gpui::point(gpui::px(10.), gpui::px(20.)));

        let keys = platform_inputs(&input("key", "", "shift-tab", &[])).unwrap();
        assert!(matches!(
            &keys[..],
            [gpui::PlatformInput::KeyDown(down), gpui::PlatformInput::KeyUp(up)]
                if down.keystroke.modifiers.shift && up.keystroke.key == "tab"
        ));
    }

    #[test]
    fn primary_is_the_platform_modifier() {
        let presses = platform_inputs(&input("down", "left", "", &["primary", "shift"])).unwrap();
        let [gpui::PlatformInput::MouseDown(down)] = &presses[..] else {
            panic!("a press is one mouse down");
        };
        assert!(down.modifiers.shift);
        assert_eq!(down.modifiers.platform, cfg!(target_os = "macos"));
        assert_eq!(down.modifiers.control, !cfg!(target_os = "macos"));
    }

    #[test]
    fn unknown_kinds_and_keystrokes_are_refused() {
        assert!(platform_inputs(&input("wiggle", "", "", &[])).is_err());
        assert!(platform_inputs(&input("key", "", "", &[])).is_err());
    }
}
