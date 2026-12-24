//! `phx-pointer` containers: a press, the moves while held, and the release of the primary
//! button that started on the container, as `[phase, x, y, width, height]` (phase 0 down,
//! 1 move, 2 up), relative to the container's top-left in template points (logical pixels
//! divided by the display's UI scale, the space the app's lengths are in). Moves keep coming
//! when the pointer leaves the container (a drag can overshoot); queued moves coalesce.

use crate::event::{push_event, EventValue, InputKind, NativeEvent};
use crate::{gpui, SharedRuntime};

/// Listeners for one press run within one dispatch, far less than this apart; two real
/// presses are never this close.
const SAME_PRESS: std::time::Duration = std::time::Duration::from_millis(20);

/// An invisible layer over the container that watches the mouse.
pub(crate) fn pointer_observer(
    id: String,
    event: String,
    runtime: SharedRuntime,
    window_id: u64,
) -> impl gpui::IntoElement {
    use gpui::Styled;

    gpui::canvas(
        |bounds, window, _cx| window.insert_hitbox(bounds, gpui::HitboxBehavior::Normal),
        move |bounds, hitbox, window, _cx| {
            let key = (window_id, id.clone());

            let (down_runtime, down_event, down_key) =
                (runtime.clone(), event.clone(), key.clone());
            window.on_mouse_event(move |e: &gpui::MouseDownEvent, phase, window, _cx| {
                if phase != gpui::DispatchPhase::Bubble
                    || e.button != gpui::MouseButton::Left
                    || !hitbox.is_hovered(window)
                {
                    return;
                }
                // A press is reported once: a container painted more than once in a frame
                // has a listener per paint (the native test context shows it can be), and
                // those listeners all run within one dispatch. An older press still marked
                // held lost its release (the container stopped being drawn mid-drag), so a
                // new press replaces it instead of being ignored.
                let now = std::time::Instant::now();
                let pressed = down_runtime
                    .pointer_held
                    .lock()
                    .map(|mut held| match held.insert(down_key.clone(), now) {
                        Some(earlier) => now.duration_since(earlier) > SAME_PRESS,
                        None => true,
                    })
                    .unwrap_or(false);
                if !pressed {
                    return;
                }
                send(
                    &down_runtime,
                    window_id,
                    &down_event,
                    0.0,
                    e.position,
                    bounds,
                );
            });

            let (move_runtime, move_event, move_key) =
                (runtime.clone(), event.clone(), key.clone());
            window.on_mouse_event(move |e: &gpui::MouseMoveEvent, phase, _window, _cx| {
                if phase != gpui::DispatchPhase::Bubble || !held(&move_runtime, &move_key) {
                    return;
                }
                if e.pressed_button == Some(gpui::MouseButton::Left) {
                    send(
                        &move_runtime,
                        window_id,
                        &move_event,
                        1.0,
                        e.position,
                        bounds,
                    );
                } else {
                    // Released where the window couldn't see it (outside it).
                    release(&move_runtime, &move_key);
                    send(
                        &move_runtime,
                        window_id,
                        &move_event,
                        2.0,
                        e.position,
                        bounds,
                    );
                }
            });

            let (up_runtime, up_event) = (runtime.clone(), event.clone());
            window.on_mouse_event(move |e: &gpui::MouseUpEvent, phase, _window, _cx| {
                if phase == gpui::DispatchPhase::Bubble
                    && e.button == gpui::MouseButton::Left
                    && release(&up_runtime, &key)
                {
                    send(&up_runtime, window_id, &up_event, 2.0, e.position, bounds);
                }
            });
        },
    )
    .absolute()
    .inset_0()
}

fn held(runtime: &SharedRuntime, key: &(u64, String)) -> bool {
    runtime
        .pointer_held
        .lock()
        .map(|held| held.contains_key(key))
        .unwrap_or(false)
}

fn release(runtime: &SharedRuntime, key: &(u64, String)) -> bool {
    runtime
        .pointer_held
        .lock()
        .map(|mut held| held.remove(key).is_some())
        .unwrap_or(false)
}

fn send(
    runtime: &SharedRuntime,
    window_id: u64,
    event: &str,
    phase: f64,
    position: gpui::Point<gpui::Pixels>,
    bounds: gpui::Bounds<gpui::Pixels>,
) {
    let scale = f64::from(runtime.ui_scale());
    let x = f32::from(position.x - bounds.origin.x) as f64 / scale;
    let y = f32::from(position.y - bounds.origin.y) as f64 / scale;
    let w = f32::from(bounds.size.width) as f64 / scale;
    let h = f32::from(bounds.size.height) as f64 / scale;
    let _ = push_event(
        runtime,
        NativeEvent::Input {
            kind: InputKind::Pointer,
            window_id,
            event: event.to_string(),
            value: Some(EventValue::Numbers(vec![phase, x, y, w, h])),
            masked: false,
        },
    );
}

/// Whether `event` is a pointer move (which a later move of the same pointer replaces).
pub(crate) fn is_move(event: &NativeEvent) -> Option<(u64, &str)> {
    match event {
        NativeEvent::Input {
            kind: InputKind::Pointer,
            window_id,
            event,
            value: Some(EventValue::Numbers(values)),
            ..
        } if values.first() == Some(&1.0) => Some((*window_id, event.as_str())),
        _ => None,
    }
}
