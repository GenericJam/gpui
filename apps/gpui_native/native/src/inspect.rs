//! Live inspection of running windows (`GPUI.Inspector`): where each element was laid
//! out in the last complete frame, real pointer, key and text input dispatched into a
//! window as the platform would (independent of which window has focus), and the
//! window's place on screen and pixels.
//!
//! Layout recording is off until the first `inspect_layout` (or `GPUI_INSPECT=1`), so a
//! window that nobody inspects pays nothing. While on, every container, text run and
//! image records its bounds, paint order and (containers) interactive features each
//! frame; a frame's layout is published when its last element has been prepainted.

use crate::*;
use std::sync::atomic::{AtomicBool, Ordering};

/// One element as laid out in a frame. Coordinates are window points (the space
/// pointer input uses), origin at the window content's top-left.
#[derive(Clone, Debug, NifMap)]
pub(crate) struct InspectElement {
    /// The element's stable `id`, when it has one.
    pub(crate) id: Option<String>,
    /// Pre-order position in the rendered tree (every element and text run counts).
    pub(crate) index: u32,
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
    /// A text run's text.
    pub(crate) text: Option<String>,
}

/// What an element contributes to the layout, besides its bounds.
pub(crate) struct InspectMeta {
    pub(crate) id: Option<String>,
    pub(crate) index: u32,
    pub(crate) tag: String,
    pub(crate) features: Vec<String>,
    pub(crate) role: Option<String>,
    pub(crate) label: Option<String>,
    pub(crate) text: Option<String>,
}

impl InspectMeta {
    /// A text run or image: no id, no interactions.
    pub(crate) fn leaf(
        index: usize,
        tag: &str,
        label: Option<String>,
        text: Option<String>,
    ) -> Self {
        Self {
            id: None,
            index: index as u32,
            tag: tag.to_string(),
            features: Vec::new(),
            role: None,
            label,
            text,
        }
    }
}

#[derive(Default)]
struct WindowLayout {
    building: Vec<InspectElement>,
    published: Vec<InspectElement>,
    frame: u64,
    /// The frame's end marker has run; later records are deferred elements of that frame.
    closed: bool,
    viewport: (f64, f64),
}

/// What a record belongs to: a window's own content, or an open dialog's content, which
/// gpui renders as a view of its own (a frame of one need not repaint the other).
pub(crate) const CONTENT_LAYER: u8 = 0;
pub(crate) const DIALOG_LAYER: u8 = 1;

thread_local! {
    /// The layer of the root being rendered: observers created meanwhile record into it.
    static LAYER: std::cell::Cell<u8> = const { std::cell::Cell::new(CONTENT_LAYER) };
}

/// Runs `render` so the observers it creates record into `layer`.
pub(crate) fn in_layer<R>(layer: u8, render: impl FnOnce() -> R) -> R {
    let previous = LAYER.with(|current| current.replace(layer));
    let result = render();
    LAYER.with(|current| current.set(previous));
    result
}

fn current_layer() -> u8 {
    LAYER.with(|current| current.get())
}

type LayerKey = (u64, u8);

pub(crate) struct Inspector {
    enabled: AtomicBool,
    layers: Mutex<HashMap<LayerKey, WindowLayout>>,
}

/// A published layout: the frame number, the window's content size in points, and its
/// elements in paint order (an open dialog's after the window's own).
pub(crate) struct WindowSnapshot {
    pub(crate) frame: u64,
    pub(crate) viewport: (f64, f64),
    pub(crate) elements: Vec<InspectElement>,
}

impl Inspector {
    pub(crate) fn new() -> Self {
        Self {
            enabled: AtomicBool::new(std::env::var_os("GPUI_INSPECT").is_some_and(|v| v == "1")),
            layers: Mutex::new(HashMap::new()),
        }
    }

    pub(crate) fn enabled(&self) -> bool {
        self.enabled.load(Ordering::Acquire)
    }

    /// Turns recording on; true when it was off (the caller should request a frame).
    pub(crate) fn enable(&self) -> bool {
        !self.enabled.swap(true, Ordering::AcqRel)
    }

    fn begin_frame(&self, key: LayerKey, viewport: (f64, f64)) {
        if let Ok(mut layers) = self.layers.lock() {
            let layout = layers.entry(key).or_default();
            layout.building.clear();
            layout.closed = false;
            layout.viewport = viewport;
        }
    }

    fn record(&self, key: LayerKey, meta: &InspectMeta, bounds: gpui::Bounds<gpui::Pixels>) {
        if let Ok(mut layers) = self.layers.lock() {
            let layout = layers.entry(key).or_default();
            // Deferred elements (popovers, menus) are prepainted after the root, past the
            // frame's end marker: they belong to the frame just published.
            let target = if layout.closed {
                &mut layout.published
            } else {
                &mut layout.building
            };
            let order = target.len() as u32;
            target.push(InspectElement {
                id: meta.id.clone(),
                index: meta.index,
                tag: meta.tag.clone(),
                x: f32::from(bounds.origin.x) as f64,
                y: f32::from(bounds.origin.y) as f64,
                width: f32::from(bounds.size.width) as f64,
                height: f32::from(bounds.size.height) as f64,
                order,
                features: meta.features.clone(),
                role: meta.role.clone(),
                label: meta.label.clone(),
                text: meta.text.clone(),
            });
        }
    }

    fn end_frame(&self, key: LayerKey) {
        if let Ok(mut layers) = self.layers.lock() {
            let layout = layers.entry(key).or_default();
            // A frame that reused this root's last paint prepaints none of its elements:
            // what was published still stands.
            let reused = layout.building.is_empty() && !layout.published.is_empty();
            if !reused {
                layout.published = std::mem::take(&mut layout.building);
            }
            layout.closed = !reused;
            layout.frame += 1;
        }
    }

    pub(crate) fn snapshot(&self, window_id: u64) -> Option<WindowSnapshot> {
        let layers = self.layers.lock().ok()?;
        let content = layers.get(&(window_id, CONTENT_LAYER))?;
        let mut elements = content.published.clone();
        let mut frame = content.frame;
        if let Some(dialog) = layers.get(&(window_id, DIALOG_LAYER)) {
            let offset = elements.len() as u32;
            elements.extend(dialog.published.iter().map(|element| InspectElement {
                order: element.order + offset,
                ..element.clone()
            }));
            frame += dialog.frame;
        }
        Some(WindowSnapshot {
            frame,
            viewport: content.viewport,
            elements,
        })
    }

    pub(crate) fn forget(&self, window_id: u64) {
        if let Ok(mut layers) = self.layers.lock() {
            layers.retain(|(id, _layer), _layout| *id != window_id);
        }
    }

    /// A dialog closed: its content is no longer on screen.
    pub(crate) fn forget_layer(&self, window_id: u64, layer: u8) {
        if let Ok(mut layers) = self.layers.lock() {
            layers.remove(&(window_id, layer));
        }
    }
}

/// What a control component (button, input, checkbox, select, combobox, switch) records:
/// its id, kind and label. Components draw their own elements, so their parent records
/// their bounds (`children_recorder`). None for other nodes.
#[cfg(feature = "components")]
pub(crate) fn component_meta(node: &ElementNode, index: usize) -> Option<InspectMeta> {
    let (tag, id, label, features): (&str, &String, &String, &[&str]) = match node {
        ElementNode::ButtonComponent(n) => ("ui_button", &n.id, &n.label, &["click"]),
        ElementNode::InputComponent(n) => ("ui_input", &n.id, &n.label, &["focus"]),
        ElementNode::CheckboxComponent(n) => ("ui_checkbox", &n.id, &n.label, &["click"]),
        ElementNode::SelectComponent(n) => ("ui_select", &n.id, &n.label, &["click"]),
        ElementNode::ComboboxComponent(n) => ("ui_combobox", &n.id, &n.label, &["click", "focus"]),
        ElementNode::SwitchComponent(n) => ("ui_switch", &n.id, &n.label, &["click"]),
        _ => return None,
    };
    Some(InspectMeta {
        id: Some(id.clone()),
        index: index as u32,
        tag: tag.to_string(),
        features: features.iter().map(|f| f.to_string()).collect(),
        role: None,
        label: (!label.is_empty()).then(|| label.clone()),
        text: None,
    })
}

#[cfg(not(feature = "components"))]
pub(crate) fn component_meta(_node: &ElementNode, _index: usize) -> Option<InspectMeta> {
    None
}

/// Records the bounds of a container's component children, given as (position among the
/// container's children, meta) pairs.
pub(crate) fn children_recorder(
    metas: Vec<(usize, InspectMeta)>,
    runtime: SharedRuntime,
    window_id: u64,
) -> impl Fn(Vec<gpui::Bounds<gpui::Pixels>>, &mut gpui::Window, &mut gpui::App) + 'static {
    let key = (window_id, current_layer());
    move |bounds, _window, _cx| {
        for (position, meta) in &metas {
            if let Some(child) = bounds.get(*position) {
                runtime.inspector.record(key, meta, *child);
            }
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

    let key = (window_id, current_layer());
    gpui::canvas(
        move |bounds, _window, _cx| runtime.inspector.record(key, &meta, bounds),
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

/// Wraps a root (a window's content, or a dialog's) so each frame's layout starts empty
/// before its first element is prepainted and is published after its last one.
pub(crate) fn frame_bracket(
    element: gpui::AnyElement,
    runtime: SharedRuntime,
    window_id: u64,
    layer: u8,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement};

    if !runtime.inspector.enabled() {
        return element;
    }
    let key = (window_id, layer);
    let begin_runtime = runtime.clone();
    let begin = gpui::canvas(
        move |_bounds, window, _cx| {
            let size = window.viewport_size();
            begin_runtime.inspector.begin_frame(
                key,
                (f32::from(size.width) as f64, f32::from(size.height) as f64),
            );
        },
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .size_full();
    let end = gpui::canvas(
        move |_bounds, _window, _cx| runtime.inspector.end_frame(key),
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

/// Pointer, key or text input to dispatch into a window, in window points.
pub(crate) struct InjectedInput {
    pub(crate) kind: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) button: String,
    pub(crate) modifiers: Vec<String>,
    /// A keystroke (`key`) or the text to type (`text`).
    pub(crate) key: String,
    pub(crate) delta_x: f64,
    pub(crate) delta_y: f64,
}

/// One step of injected input: a platform event, or a keystroke delivered as the
/// platform would (key bindings first, then the focused text input, as typing does).
pub(crate) enum InjectedAction {
    Platform(gpui::PlatformInput),
    Keystroke(gpui::Keystroke),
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

/// The actions `input` stands for: one pointer event, one keystroke, or a keystroke per
/// character of typed text.
pub(crate) fn platform_inputs(input: &InjectedInput) -> Result<Vec<InjectedAction>, String> {
    use InjectedAction::Platform;

    let position = gpui::point(gpui::px(input.x as f32), gpui::px(input.y as f32));
    let held = modifiers(&input.modifiers);
    let button = mouse_button(&input.button);

    match input.kind.as_str() {
        "move" => Ok(vec![Platform(gpui::PlatformInput::MouseMove(
            gpui::MouseMoveEvent {
                position,
                pressed_button: button,
                modifiers: held,
            },
        ))]),
        "down" => Ok(vec![Platform(gpui::PlatformInput::MouseDown(
            gpui::MouseDownEvent {
                button: button.unwrap_or(gpui::MouseButton::Left),
                position,
                modifiers: held,
                click_count: 1,
                first_mouse: false,
            },
        ))]),
        "up" => Ok(vec![Platform(gpui::PlatformInput::MouseUp(
            gpui::MouseUpEvent {
                button: button.unwrap_or(gpui::MouseButton::Left),
                position,
                modifiers: held,
                click_count: 1,
            },
        ))]),
        "scroll" => Ok(vec![Platform(gpui::PlatformInput::ScrollWheel(
            gpui::ScrollWheelEvent {
                position,
                delta: gpui::ScrollDelta::Pixels(gpui::point(
                    gpui::px(input.delta_x as f32),
                    gpui::px(input.delta_y as f32),
                )),
                modifiers: held,
                touch_phase: gpui::TouchPhase::Moved,
            },
        ))]),
        "key" if input.key.trim().is_empty() => Err("a key needs a keystroke".to_string()),
        "key" => gpui::Keystroke::parse(&input.key)
            .map(|keystroke| vec![InjectedAction::Keystroke(keystroke)])
            .map_err(|_| format!("invalid_keystroke: {}", input.key)),
        "text" => Ok(input.key.chars().map(typed_keystroke).collect()),
        other => Err(format!("unknown_input_kind: {other}")),
    }
}

/// The keystroke typing `character` produces.
fn typed_keystroke(character: char) -> InjectedAction {
    let keystroke = match character {
        '\n' => gpui::Keystroke::parse("enter").expect("enter is a keystroke"),
        '\t' => gpui::Keystroke::parse("tab").expect("tab is a keystroke"),
        ' ' => gpui::Keystroke {
            modifiers: gpui::Modifiers::default(),
            key: "space".into(),
            key_char: Some(" ".into()),
        },
        character => gpui::Keystroke {
            modifiers: gpui::Modifiers {
                shift: character.is_uppercase(),
                ..Default::default()
            },
            key: character.to_lowercase().to_string(),
            key_char: Some(character.to_string()),
        },
    };
    InjectedAction::Keystroke(keystroke)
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

/// Where a window is: its platform, its bounds on screen in points, its scale factor,
/// and on X11 its window id.
#[derive(Clone, Debug, NifMap)]
pub(crate) struct WindowInfo {
    pub(crate) platform: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) width: f64,
    pub(crate) height: f64,
    pub(crate) scale: f64,
    pub(crate) x11_window: Option<u64>,
    pub(crate) focused: bool,
}

pub(crate) fn window_info(window: &gpui::Window) -> WindowInfo {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let bounds = window.bounds();
    // gpui's inherent `Window::window_handle` returns its own handle type; the platform
    // handle comes from the raw-window-handle trait.
    let raw = HasWindowHandle::window_handle(window).map(|handle| handle.as_raw());
    let (platform, x11_window) = match raw {
        // Xlib's window is a c_ulong, whose width varies by platform.
        #[allow(clippy::unnecessary_cast)]
        Ok(RawWindowHandle::Xlib(handle)) => ("x11", Some(handle.window as u64)),
        Ok(RawWindowHandle::Xcb(handle)) => ("x11", Some(handle.window.get() as u64)),
        Ok(RawWindowHandle::Wayland(_)) => ("wayland", None),
        Ok(RawWindowHandle::AppKit(_)) => ("macos", None),
        Ok(RawWindowHandle::Win32(_)) => ("windows", None),
        _ => ("unknown", None),
    };
    WindowInfo {
        platform: platform.to_string(),
        x: f32::from(bounds.origin.x) as f64,
        y: f32::from(bounds.origin.y) as f64,
        width: f32::from(bounds.size.width) as f64,
        height: f32::from(bounds.size.height) as f64,
        scale: window.scale_factor() as f64,
        x11_window,
        focused: window.is_window_active(),
    }
}

/// Writes an X11 window's current pixels to `path` as PNG; its size in pixels.
#[cfg(target_os = "linux")]
fn capture_x11(window: u32, path: &str) -> Result<(u32, u32), String> {
    use x11rb::protocol::xproto::{ConnectionExt, ImageFormat};

    let failed = |error: &dyn std::fmt::Display| format!("x11_capture_failed: {error}");
    let (connection, _screen) = x11rb::connect(None).map_err(|e| failed(&e))?;
    let geometry = connection
        .get_geometry(window)
        .map_err(|e| failed(&e))?
        .reply()
        .map_err(|e| failed(&e))?;
    let (width, height) = (geometry.width as u32, geometry.height as u32);
    let image = connection
        .get_image(
            ImageFormat::Z_PIXMAP,
            window,
            0,
            0,
            geometry.width,
            geometry.height,
            !0,
        )
        .map_err(|e| failed(&e))?
        .reply()
        .map_err(|e| failed(&e))?;
    if image.data.len() != (width * height * 4) as usize {
        return Err(format!(
            "x11_capture_failed: unsupported pixel format (depth {})",
            image.depth
        ));
    }
    // ZPixmap at depth 24/32 is BGRX, least significant byte first.
    let rgba = image
        .data
        .chunks_exact(4)
        .flat_map(|pixel| [pixel[2], pixel[1], pixel[0], 255])
        .collect();
    image::RgbaImage::from_raw(width, height, rgba)
        .ok_or_else(|| "x11_capture_failed: bad image size".to_string())?
        .save_with_format(path, image::ImageFormat::Png)
        .map_err(|e| failed(&e))?;
    Ok((width, height))
}

#[derive(NifMap)]
struct InspectWindow {
    window: WindowInfo,
    /// Set when `capture` wrote the window's pixels (X11); otherwise the caller captures
    /// the screen rectangle `window` covers with the platform's tool.
    captured: Option<String>,
    capture_error: Option<String>,
}

/// The window's place on screen; with a non-empty `capture` path on X11, also its pixels
/// written there as PNG.
pub(crate) fn inspect_window_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
    capture: String,
) -> NifResult<Term<'a>> {
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::Describe {
        runtime_id: runtime.id,
        window_id,
        reply,
    };
    let window = match execute_window_command_with_timeout(
        &runtime,
        command,
        receiver,
        std::time::Duration::from_secs(5),
    ) {
        Ok(window) => window,
        Err(reason) => return Ok((atoms::error(), reason).encode(env)),
    };

    let (captured, capture_error) = match (capture.is_empty(), window.x11_window) {
        (true, _) | (false, None) => (None, None),
        #[cfg(target_os = "linux")]
        (false, Some(xid)) => match capture_x11(xid as u32, &capture) {
            Ok(_size) => (Some(capture.clone()), None),
            Err(reason) => (None, Some(reason)),
        },
        #[cfg(not(target_os = "linux"))]
        (false, Some(_xid)) => (None, None),
    };

    Ok((
        atoms::ok(),
        InspectWindow {
            window,
            captured,
            capture_error,
        },
    )
        .encode(env))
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
    fn a_move_while_dragging_holds_the_button_and_a_key_is_one_keystroke() {
        let moves = platform_inputs(&input("move", "left", "", &[])).unwrap();
        let [InjectedAction::Platform(gpui::PlatformInput::MouseMove(moved))] = &moves[..] else {
            panic!("a move is one mouse move");
        };
        assert_eq!(moved.pressed_button, Some(gpui::MouseButton::Left));
        assert_eq!(moved.position, gpui::point(gpui::px(10.), gpui::px(20.)));

        let keys = platform_inputs(&input("key", "", "shift-tab", &[])).unwrap();
        assert!(matches!(
            &keys[..],
            [InjectedAction::Keystroke(keystroke)]
                if keystroke.modifiers.shift && keystroke.key == "tab"
        ));
    }

    #[test]
    fn typed_text_is_one_keystroke_per_character_carrying_it() {
        let typed = platform_inputs(&input("text", "", "aB é", &[])).unwrap();
        let typed: Vec<_> = typed
            .iter()
            .map(|action| match action {
                InjectedAction::Keystroke(keystroke) => (
                    keystroke.key.clone(),
                    keystroke.key_char.clone(),
                    keystroke.modifiers.shift,
                ),
                InjectedAction::Platform(_) => panic!("typing is keystrokes"),
            })
            .collect();
        assert_eq!(typed.len(), 4);
        assert_eq!(typed[0].1.as_deref(), Some("a"));
        assert_eq!(typed[1].1.as_deref(), Some("B"));
        assert_eq!(typed[2].0, "space");
        assert_eq!(typed[3].1.as_deref(), Some("é"));
    }

    #[test]
    fn primary_is_the_platform_modifier() {
        let presses = platform_inputs(&input("down", "left", "", &["primary", "shift"])).unwrap();
        let [InjectedAction::Platform(gpui::PlatformInput::MouseDown(down))] = &presses[..] else {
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
