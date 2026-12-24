//! Real platform input, observed for `GPUI.Inspector.record_start`: what a person does in
//! a window (presses, releases, scrolls, keystrokes, files dragged in, text an input
//! method composes), as gpui's input observers (`gpui::observe_platform_input` and
//! `gpui::observe_platform_ime`, vendored-gpui patches) see it before the window handles
//! it. Simulated input (`GPUI.Inspector` actions) never reaches them.
//!
//! Nothing is kept until a runtime starts observing (`observe_input` "start"); while it
//! does, its windows' input is queued until the next "drain" (at most `QUEUE_LIMIT`
//! events, the oldest dropped first).

use crate::*;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{LazyLock, Weak};

const QUEUE_LIMIT: usize = 10_000;

/// One input event in a window, at window content points (as `GPUI.Inspector` targets).
#[derive(Clone, Debug, PartialEq, NifMap)]
pub(crate) struct ObservedInput {
    pub(crate) window_id: u64,
    /// `down`, `up`, `scroll`, `pinch`, `touch`, `key`, `key_up`, `file_enter`, `file_drop`,
    /// `file_exit` or `compose` (an input method's edit of the focused text input).
    pub(crate) kind: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    /// `left`, `right` or `middle` (a press or release), else empty.
    pub(crate) button: String,
    /// A press or release's click count: 2 for the second click of a double click; a
    /// touch's finger.
    pub(crate) clicks: u64,
    /// Held modifiers: `ctrl`, `alt`, `shift`, `cmd`, `fn`.
    pub(crate) modifiers: Vec<String>,
    /// A keystroke's (or a released key's) key (`a`, `enter`, `tab`, `left`, ...); a pinch
    /// or touch step's phase (`start`, `move`, `end`, `cancel`); a composition edit's:
    /// `mark` (text shown marked; empty cancels), `commit` (text in its place) or `keep`
    /// (the marked text kept as it is).
    pub(crate) key: String,
    /// The text the keystroke types, if any; the text composed or committed.
    pub(crate) text: Option<String>,
    /// A keystroke that is the auto-repeat of a key held down (`KeyDownEvent::is_held`).
    pub(crate) held: bool,
    /// A scroll's distance in points, as gpui reports it (positive moves content down/right).
    pub(crate) dx: f64,
    pub(crate) dy: f64,
    /// The files dragged in (`file_enter`).
    pub(crate) paths: Vec<String>,
    /// The inspector's layout frame of the window when the input arrived.
    pub(crate) frame: u64,
    /// The text of the focused text field before the input was handled (none: no text
    /// field has the focus, or the focused field is masked): what a person typed up to a
    /// key or click that ends it.
    pub(crate) value: Option<String>,
    /// Whether the focused text field when the input arrived was masked.
    pub(crate) masked: bool,
    /// When it arrived, in wall-clock milliseconds since the UNIX epoch: used to measure
    /// how long a press or touch was held and to order recorded inputs against stub controls.
    pub(crate) time_ms: u64,
}

/// A runtime's observation: on or off, and what was observed since the last drain.
pub(crate) struct Recorder {
    on: AtomicBool,
    queue: Mutex<std::collections::VecDeque<ObservedInput>>,
    /// The window and text of the newest input observed, when it was a key down that
    /// typed text (kept across drains).
    typed: Mutex<Option<(u64, String)>>,
}

/// How many runtimes observe: none, and input costs one atomic load.
static OBSERVING: AtomicUsize = AtomicUsize::new(0);

/// A platform window's runtime and window id.
type WindowOwner = (Weak<crate::runtime::RuntimeState>, u64);

/// Each platform window's runtime and window id.
static WINDOWS: LazyLock<Mutex<HashMap<gpui::WindowId, WindowOwner>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

impl Recorder {
    pub(crate) fn new() -> Self {
        Self {
            on: AtomicBool::new(false),
            queue: Mutex::new(std::collections::VecDeque::new()),
            typed: Mutex::new(None),
        }
    }

    fn start(&self) {
        if let Ok(mut queue) = self.queue.lock() {
            queue.clear();
        }
        if !self.on.swap(true, Ordering::AcqRel) {
            OBSERVING.fetch_add(1, Ordering::AcqRel);
        }
    }

    fn stop(&self) {
        if self.on.swap(false, Ordering::AcqRel) {
            OBSERVING.fetch_sub(1, Ordering::AcqRel);
        }
    }

    fn push(&self, input: ObservedInput) {
        // X11 and Wayland compose a dead key's character into the key down that ends it,
        // then put the key's text in place of the marked accent: that commit is the key's
        // own typing, observed already. Replayed too, a multi-line run would type it twice.
        let typed = (input.kind == "key")
            .then(|| input.text.clone().map(|text| (input.window_id, text)))
            .flatten();
        if let Ok(mut last) = self.typed.lock() {
            let same_typing = input.kind == "compose"
                && input.key == "commit"
                && last.as_ref().is_some_and(|(window_id, text)| {
                    *window_id == input.window_id && input.text.as_ref() == Some(text)
                });
            *last = typed;
            if same_typing {
                return;
            }
        }
        if let Ok(mut queue) = self.queue.lock() {
            if queue.len() >= QUEUE_LIMIT {
                queue.pop_front();
            }
            queue.push_back(input);
        }
    }

    fn drain(&self) -> Vec<ObservedInput> {
        self.queue
            .lock()
            .map(|mut queue| queue.drain(..).collect())
            .unwrap_or_default()
    }
}

impl Drop for Recorder {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Starts showing real platform input to `observe` (once per process).
pub(crate) fn install() {
    gpui::observe_platform_input(observe);
    gpui::observe_platform_ime(observe_ime);
}

/// Notes which runtime and window id platform window `id` is.
pub(crate) fn register(id: gpui::WindowId, runtime: &SharedRuntime, window_id: u64) {
    if let Ok(mut windows) = WINDOWS.lock() {
        windows.insert(id, (Arc::downgrade(runtime), window_id));
    }
}

/// The runtime and window id of `window`, while both are open.
#[cfg(feature = "components")]
pub(crate) fn owner(window: &gpui::Window) -> Option<(SharedRuntime, u64)> {
    let windows = WINDOWS.lock().ok()?;
    let (runtime, window_id) = windows.get(&window.window_handle().window_id())?;
    Some((runtime.upgrade()?, *window_id))
}

/// Forgets a platform window that closed.
pub(crate) fn forget(id: gpui::WindowId) {
    if let Ok(mut windows) = WINDOWS.lock() {
        windows.remove(&id);
    }
}

fn observe(event: &gpui::PlatformInput, window: &gpui::Window) {
    record(window, |origin, line_height| {
        observed(event, origin, line_height)
    });
}

fn observe_ime(edit: gpui::PlatformImeEdit<'_>, window: &gpui::Window) {
    record(window, |_origin, _line_height| Some(composed(edit)));
}

/// Queues what `observation` makes of an event in `window` (given where its content
/// starts and its line height) for the runtime recording it, if any.
fn record(
    window: &gpui::Window,
    observation: impl FnOnce(gpui::Point<gpui::Pixels>, gpui::Pixels) -> Option<ObservedInput>,
) {
    if OBSERVING.load(Ordering::Acquire) == 0 {
        return;
    }
    let found = WINDOWS
        .lock()
        .ok()
        .and_then(|windows| windows.get(&window.window_handle().window_id()).cloned());
    let Some((runtime, window_id)) = found else {
        return;
    };
    let Some(runtime) = runtime.upgrade() else {
        return;
    };
    if !runtime.recorder.on.load(Ordering::Acquire) {
        return;
    }
    let origin = crate::window::content_bounds(window).origin;
    if let Some(mut input) = observation(origin, window.line_height()) {
        input.window_id = window_id;
        input.frame = runtime.inspector.frame(window_id);
        input.time_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| {
                u64::try_from(since.as_millis()).unwrap_or(u64::MAX)
            });
        let (value, masked) = focused_field(&runtime, window_id, window);
        input.value = value;
        input.masked = masked;
        if masked {
            redact_masked(&mut input);
        }
        runtime.recorder.push(input);
    }
}

/// An input method's edit of the focused text input.
pub(crate) fn composed(edit: gpui::PlatformImeEdit<'_>) -> ObservedInput {
    let (phase, text) = match edit {
        gpui::PlatformImeEdit::Mark(text) => ("mark", Some(text.to_string())),
        gpui::PlatformImeEdit::Commit(text) => ("commit", Some(text.to_string())),
        gpui::PlatformImeEdit::Unmark => ("keep", None),
    };
    ObservedInput {
        key: phase.to_string(),
        text,
        ..input("compose", gpui::Point::default())
    }
}

/// The text and masked state of `window_id`'s focused text field before the input
/// arriving now is handled. Masked fields never return their text.
fn focused_field(
    runtime: &crate::runtime::RuntimeState,
    window_id: u64,
    window: &gpui::Window,
) -> (Option<String>, bool) {
    let focused = runtime.focus_handles.lock().ok().and_then(|handles| {
        handles
            .iter()
            .find(|((owner, _id), handle)| *owner == window_id && handle.is_focused(window))
            .map(|((_owner, id), _handle)| id.clone())
    });
    let Some(focused) = focused else {
        return (None, false);
    };
    let field = runtime
        .text_fields
        .lock()
        .ok()
        .and_then(|fields| fields.get(&(window_id, focused)).cloned());
    let Some((key, masked)) = field else {
        return (None, false);
    };
    if masked {
        return (None, true);
    }
    let value = runtime
        .input_values
        .lock()
        .ok()
        .and_then(|values| values.get(&key).cloned());
    (value, false)
}

/// Removes typed or composed characters from input directed at a masked field so secrets
/// never leave the native layer. Only navigation, submit, F keys (without alt) and
/// cmd/ctrl shortcuts without alt keep their key name and modifiers.
pub(crate) fn redact_masked(input: &mut ObservedInput) {
    input.value = None;
    input.masked = true;
    match input.kind.as_str() {
        "compose" => {
            input.text = None;
        }
        "key" | "key_up" => {
            let has_alt = input.modifiers.iter().any(|m| m == "alt");
            let has_cmd_or_ctrl = input
                .modifiers
                .iter()
                .any(|m| matches!(m.as_str(), "ctrl" | "cmd"));
            let keep = !has_alt && (has_cmd_or_ctrl || is_navigation_key(&input.key));
            input.text = None;
            if !keep {
                input.key.clear();
                input.modifiers.clear();
            }
        }
        _ => {}
    }
}

fn is_navigation_key(key: &str) -> bool {
    matches!(
        key,
        "tab"
            | "enter"
            | "escape"
            | "up"
            | "down"
            | "left"
            | "right"
            | "home"
            | "end"
            | "pageup"
            | "pagedown"
    ) || key
        .strip_prefix('f')
        .and_then(|n| n.parse::<u8>().ok())
        .is_some_and(|n| (1..=24).contains(&n))
}

fn button_name(button: gpui::MouseButton) -> &'static str {
    match button {
        gpui::MouseButton::Left => "left",
        gpui::MouseButton::Right => "right",
        gpui::MouseButton::Middle => "middle",
        _ => "other",
    }
}

fn modifier_names(modifiers: &gpui::Modifiers) -> Vec<String> {
    [
        (modifiers.control, "ctrl"),
        (modifiers.alt, "alt"),
        (modifiers.shift, "shift"),
        (modifiers.platform, "cmd"),
        (modifiers.function, "fn"),
    ]
    .into_iter()
    .filter(|(held, _name)| *held)
    .map(|(_held, name)| name.to_string())
    .collect()
}

fn input(kind: &str, position: gpui::Point<gpui::Pixels>) -> ObservedInput {
    ObservedInput {
        window_id: 0,
        kind: kind.to_string(),
        x: f32::from(position.x) as f64,
        y: f32::from(position.y) as f64,
        button: String::new(),
        clicks: 0,
        modifiers: Vec::new(),
        key: String::new(),
        text: None,
        held: false,
        dx: 0.0,
        dy: 0.0,
        paths: Vec::new(),
        frame: 0,
        value: None,
        masked: false,
        time_ms: 0,
    }
}

fn phase_name(phase: gpui::TouchPhase) -> &'static str {
    match phase {
        gpui::TouchPhase::Started => "start",
        gpui::TouchPhase::Moved => "move",
        gpui::TouchPhase::Ended => "end",
        gpui::TouchPhase::Cancelled => "cancel",
    }
}

/// What `event` is worth recording, at content position (`origin` is where the content
/// starts in the window); moves and modifier changes are not.
pub(crate) fn observed(
    event: &gpui::PlatformInput,
    origin: gpui::Point<gpui::Pixels>,
    line_height: gpui::Pixels,
) -> Option<ObservedInput> {
    use gpui::{FileDropEvent, PlatformInput};

    let at = |position: gpui::Point<gpui::Pixels>| position - origin;
    match event {
        PlatformInput::MouseDown(event) => Some(ObservedInput {
            button: button_name(event.button).to_string(),
            clicks: event.click_count as u64,
            modifiers: modifier_names(&event.modifiers),
            ..input("down", at(event.position))
        }),
        PlatformInput::MouseUp(event) => Some(ObservedInput {
            button: button_name(event.button).to_string(),
            clicks: event.click_count as u64,
            modifiers: modifier_names(&event.modifiers),
            ..input("up", at(event.position))
        }),
        PlatformInput::ScrollWheel(event) => {
            let delta = event.delta.pixel_delta(line_height);
            Some(ObservedInput {
                dx: f32::from(delta.x) as f64,
                dy: f32::from(delta.y) as f64,
                modifiers: modifier_names(&event.modifiers),
                ..input("scroll", at(event.position))
            })
        }
        // A step of a trackpad pinch: its phase as `key`, its magnification as `dx`.
        PlatformInput::Pinch(event) => Some(ObservedInput {
            dx: f64::from(event.delta),
            key: phase_name(event.phase).to_string(),
            modifiers: modifier_names(&event.modifiers),
            ..input("pinch", at(event.position))
        }),
        // A finger on a touch screen: its phase as `key`, which finger as `clicks`.
        PlatformInput::Touch(event) => Some(ObservedInput {
            key: phase_name(event.phase).to_string(),
            clicks: event.id.0,
            ..input("touch", at(event.position))
        }),
        PlatformInput::KeyDown(event) => Some(ObservedInput {
            modifiers: modifier_names(&event.keystroke.modifiers),
            key: event.keystroke.key.clone(),
            text: event.keystroke.key_char.clone(),
            held: event.is_held,
            ..input("key", gpui::Point::default())
        }),
        PlatformInput::KeyUp(event) => Some(ObservedInput {
            modifiers: modifier_names(&event.keystroke.modifiers),
            key: event.keystroke.key.clone(),
            ..input("key_up", gpui::Point::default())
        }),
        PlatformInput::FileDrop(FileDropEvent::Entered { position, paths }) => {
            Some(ObservedInput {
                paths: paths
                    .paths()
                    .iter()
                    .map(|path| path.to_string_lossy().into_owned())
                    .collect(),
                ..input("file_enter", at(*position))
            })
        }
        PlatformInput::FileDrop(FileDropEvent::Submit { position }) => {
            Some(input("file_drop", at(*position)))
        }
        PlatformInput::FileDrop(FileDropEvent::Exited) => {
            Some(input("file_exit", gpui::Point::default()))
        }
        _ => None,
    }
}

/// `action` "start" clears and starts observing, "drain" returns what was observed since
/// the last call, "stop" returns it and stops.
pub(crate) fn observe_input_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    action: String,
) -> NifResult<Term<'a>> {
    let recorder = &runtime.state.recorder;
    let inputs = match action.as_str() {
        "start" => {
            recorder.start();
            Vec::new()
        }
        "drain" => recorder.drain(),
        "stop" => {
            recorder.stop();
            recorder.drain()
        }
        other => return Ok((atoms::error(), format!("unknown action: {other}")).encode(env)),
    };
    Ok((atoms::ok(), inputs).encode(env))
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui::{point, px};

    fn origin() -> gpui::Point<gpui::Pixels> {
        point(px(0.0), px(28.0))
    }

    #[test]
    fn a_touch_is_at_content_points_with_its_phase_and_finger() {
        let touch = gpui::PlatformInput::Touch(gpui::TouchEvent {
            id: gpui::TouchId(2),
            phase: gpui::TouchPhase::Moved,
            position: point(px(40.0), px(78.0)),
            force: None,
        });
        let observed = observed(&touch, origin(), px(16.0)).unwrap();
        assert_eq!(
            (observed.kind.as_str(), observed.x, observed.y),
            ("touch", 40.0, 50.0)
        );
        assert_eq!((observed.key.as_str(), observed.clicks), ("move", 2));
    }

    #[test]
    fn presses_are_at_content_points_with_button_clicks_and_modifiers() {
        let event = gpui::PlatformInput::MouseDown(gpui::MouseDownEvent {
            button: gpui::MouseButton::Right,
            position: point(px(10.0), px(48.0)),
            modifiers: gpui::Modifiers {
                shift: true,
                platform: true,
                ..Default::default()
            },
            click_count: 2,
            first_mouse: false,
        });
        let observed = observed(&event, origin(), px(20.0)).unwrap();
        assert_eq!(observed.kind, "down");
        assert_eq!((observed.x, observed.y), (10.0, 20.0));
        assert_eq!(observed.button, "right");
        assert_eq!(observed.clicks, 2);
        assert_eq!(observed.modifiers, vec!["shift", "cmd"]);
    }

    // What X11 (xkb compose) and Wayland deliver for ´ then e: the dead key's key down
    // (no text), the accent marked, the key down typing é, then é put in place of the
    // accent through the input handler.
    #[test]
    fn a_dead_key_sequence_records_its_typing_once() {
        let key = |key: &str, text: Option<&str>| {
            let event = gpui::PlatformInput::KeyDown(gpui::KeyDownEvent {
                keystroke: gpui::Keystroke {
                    modifiers: gpui::Modifiers::default(),
                    key: key.into(),
                    key_char: text.map(Into::into),
                },
                is_held: false,
                prefer_character_input: false,
            });
            ObservedInput {
                window_id: 1,
                ..observed(&event, origin(), px(20.0)).unwrap()
            }
        };
        let ime = |edit| ObservedInput {
            window_id: 1,
            ..composed(edit)
        };
        let recorder = Recorder::new();
        recorder.push(key("dead_acute", None));
        recorder.push(ime(gpui::PlatformImeEdit::Mark("´")));
        recorder.push(key("eacute", Some("é")));
        // Drained between the key and its commit: still the key's.
        let first = recorder.drain();
        recorder.push(ime(gpui::PlatformImeEdit::Commit("é")));
        // An input method's own commit (a candidate chosen) is kept.
        recorder.push(ime(gpui::PlatformImeEdit::Mark("にほん")));
        recorder.push(ime(gpui::PlatformImeEdit::Commit("日本")));
        // As is one after a key down in another window.
        recorder.push(key("x", Some("x")));
        recorder.push(ObservedInput {
            window_id: 2,
            ..ime(gpui::PlatformImeEdit::Commit("x"))
        });

        let steps = |inputs: Vec<ObservedInput>| -> Vec<(String, String, Option<String>)> {
            inputs
                .into_iter()
                .map(|input| (input.kind, input.key, input.text))
                .collect()
        };
        let step = |kind: &str, key: &str, text: Option<&str>| {
            (kind.to_string(), key.to_string(), text.map(String::from))
        };
        assert_eq!(
            steps(first),
            [
                step("key", "dead_acute", None),
                step("compose", "mark", Some("´")),
                step("key", "eacute", Some("é")),
            ]
        );
        assert_eq!(
            steps(recorder.drain()),
            [
                step("compose", "mark", Some("にほん")),
                step("compose", "commit", Some("日本")),
                step("key", "x", Some("x")),
                step("compose", "commit", Some("x")),
            ]
        );
    }

    #[test]
    fn input_method_edits_are_compositions_with_their_phase_and_text() {
        let phase_and_text = |edit| {
            let observed = composed(edit);
            assert_eq!(observed.kind, "compose");
            (observed.key, observed.text)
        };
        assert_eq!(
            phase_and_text(gpui::PlatformImeEdit::Mark("にほん")),
            ("mark".to_string(), Some("にほん".to_string()))
        );
        assert_eq!(
            phase_and_text(gpui::PlatformImeEdit::Commit("日本")),
            ("commit".to_string(), Some("日本".to_string()))
        );
        assert_eq!(
            phase_and_text(gpui::PlatformImeEdit::Unmark),
            ("keep".to_string(), None)
        );
    }

    #[test]
    fn keystrokes_carry_their_key_and_typed_text() {
        let event = gpui::PlatformInput::KeyDown(gpui::KeyDownEvent {
            keystroke: gpui::Keystroke {
                modifiers: gpui::Modifiers {
                    shift: true,
                    ..Default::default()
                },
                key: "a".into(),
                key_char: Some("A".into()),
            },
            is_held: false,
            prefer_character_input: false,
        });
        let observed = observed(&event, origin(), px(20.0)).unwrap();
        assert_eq!(observed.kind, "key");
        assert_eq!(observed.key, "a");
        assert_eq!(observed.text.as_deref(), Some("A"));
        assert_eq!(observed.modifiers, vec!["shift"]);
        assert!(!observed.held);
    }

    #[test]
    fn a_held_key_down_is_observed_as_an_auto_repeat() {
        let event = gpui::PlatformInput::KeyDown(gpui::KeyDownEvent {
            keystroke: gpui::Keystroke {
                modifiers: Default::default(),
                key: "left".into(),
                key_char: None,
            },
            is_held: true,
            prefer_character_input: false,
        });
        let observed = observed_none(&event).unwrap();
        assert_eq!(
            (observed.kind.as_str(), observed.key.as_str()),
            ("key", "left")
        );
        assert!(observed.held);
    }

    #[test]
    fn a_key_coming_up_is_observed_with_its_key() {
        let event = gpui::PlatformInput::KeyUp(gpui::KeyUpEvent {
            keystroke: gpui::Keystroke {
                modifiers: gpui::Modifiers {
                    shift: true,
                    ..Default::default()
                },
                key: "1".into(),
                key_char: None,
            },
        });
        let observed = observed_none(&event).unwrap();
        assert_eq!(
            (observed.kind.as_str(), observed.key.as_str()),
            ("key_up", "1")
        );
        assert_eq!(observed.modifiers, vec!["shift"]);
        assert!(!observed.held);
    }

    #[test]
    fn line_scrolls_become_points_and_moves_are_left_out() {
        let scroll = gpui::PlatformInput::ScrollWheel(gpui::ScrollWheelEvent {
            position: point(px(5.0), px(30.0)),
            delta: gpui::ScrollDelta::Lines(point(0.0, -3.0)),
            modifiers: Default::default(),
            touch_phase: gpui::TouchPhase::Moved,
        });
        let observed = observed(&scroll, origin(), px(20.0)).unwrap();
        assert_eq!(
            (observed.kind.as_str(), observed.dx, observed.dy),
            ("scroll", 0.0, -60.0)
        );

        let moved = gpui::PlatformInput::MouseMove(gpui::MouseMoveEvent {
            position: point(px(5.0), px(30.0)),
            pressed_button: None,
            modifiers: Default::default(),
        });
        assert_eq!(observed_none(&moved), None);
    }

    fn observed_none(event: &gpui::PlatformInput) -> Option<ObservedInput> {
        observed(event, origin(), px(20.0))
    }

    #[test]
    fn a_drain_empties_the_queue_and_the_oldest_go_first_when_full() {
        let recorder = Recorder::new();
        recorder.start();
        for n in 0..(QUEUE_LIMIT + 2) {
            recorder.push(ObservedInput {
                clicks: n as u64,
                ..input("down", gpui::Point::default())
            });
        }
        let drained = recorder.drain();
        assert_eq!(drained.len(), QUEUE_LIMIT);
        assert_eq!(drained[0].clicks, 2);
        assert!(recorder.drain().is_empty());
        recorder.stop();
    }

    #[test]
    fn redact_masked_strips_typed_characters_and_value_but_keeps_navigation_keys() {
        let mut typed = ObservedInput {
            key: "s".into(),
            text: Some("S".into()),
            modifiers: vec!["shift".into()],
            value: Some("hunter2".into()),
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut typed);
        assert!(typed.masked);
        assert_eq!(typed.value, None);
        assert_eq!(typed.text, None);
        assert_eq!(typed.key, "");
        assert!(typed.modifiers.is_empty());

        let mut backspace = ObservedInput {
            key: "backspace".into(),
            value: Some("hunter2".into()),
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut backspace);
        assert!(backspace.masked);
        assert_eq!(backspace.key, "");
        assert_eq!(backspace.value, None);

        let mut enter = ObservedInput {
            key: "enter".into(),
            text: Some("\r".into()),
            value: Some("hunter2".into()),
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut enter);
        assert!(enter.masked);
        assert_eq!(enter.key, "enter");
        assert_eq!(enter.text, None);
        assert_eq!(enter.value, None);

        let mut paste = ObservedInput {
            key: "v".into(),
            modifiers: vec!["cmd".into()],
            text: Some("v".into()),
            value: Some("hunter2".into()),
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut paste);
        assert!(paste.masked);
        assert_eq!(paste.key, "v");
        assert_eq!(paste.modifiers, vec!["cmd"]);
        assert_eq!(paste.text, None);
        assert_eq!(paste.value, None);

        let mut composed = ObservedInput {
            key: "commit".into(),
            text: Some("秘密".into()),
            value: Some("秘密".into()),
            ..input("compose", gpui::Point::default())
        };
        redact_masked(&mut composed);
        assert!(composed.masked);
        assert_eq!(composed.key, "commit");
        assert_eq!(composed.text, None);
        assert_eq!(composed.value, None);
    }

    #[test]
    fn redact_masked_clears_option_altgr_dead_keys_and_shift_combos() {
        // Option+g on macOS (produces ©).
        let mut option_key = ObservedInput {
            key: "g".into(),
            modifiers: vec!["alt".into()],
            text: Some("©".into()),
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut option_key);
        assert_eq!(option_key.key, "");
        assert_eq!(option_key.text, None);
        assert!(option_key.modifiers.is_empty());

        // AltGr (Ctrl+Alt+e on Windows/Linux, produces €).
        let mut altgr = ObservedInput {
            key: "e".into(),
            modifiers: vec!["ctrl".into(), "alt".into()],
            text: Some("€".into()),
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut altgr);
        assert_eq!(altgr.key, "");
        assert_eq!(altgr.text, None);
        assert!(altgr.modifiers.is_empty());

        // Dead keys (with or without modifiers).
        let mut dead = ObservedInput {
            key: "dead_acute".into(),
            modifiers: vec!["alt".into()],
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut dead);
        assert_eq!(dead.key, "");
        assert!(dead.modifiers.is_empty());

        // Shift+symbol without text (e.g. key_up or layout-shifted key).
        let mut shifted = ObservedInput {
            key: "!".into(),
            modifiers: vec!["shift".into()],
            ..input("key_up", gpui::Point::default())
        };
        redact_masked(&mut shifted);
        assert_eq!(shifted.key, "");
        assert!(shifted.modifiers.is_empty());

        // Navigation with Shift, F keys, and Cmd/Ctrl shortcuts without Alt stay.
        let mut shift_tab = ObservedInput {
            key: "tab".into(),
            modifiers: vec!["shift".into()],
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut shift_tab);
        assert_eq!(shift_tab.key, "tab");
        assert_eq!(shift_tab.modifiers, vec!["shift"]);

        let mut f5 = ObservedInput {
            key: "f5".into(),
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut f5);
        assert_eq!(f5.key, "f5");

        let mut cmd_alt = ObservedInput {
            key: "k".into(),
            modifiers: vec!["cmd".into(), "alt".into()],
            ..input("key", gpui::Point::default())
        };
        redact_masked(&mut cmd_alt);
        assert_eq!(cmd_alt.key, "");
        assert!(cmd_alt.modifiers.is_empty());
    }
}
