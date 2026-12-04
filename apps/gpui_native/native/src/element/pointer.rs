//! `phx-pointer` containers: a press, the moves while held, and the release of the primary
//! button that started on the container, as `[phase, x, y, width, height]` (phase 0 down,
//! 1 move, 2 up), relative to the container's top-left in logical pixels. Moves keep coming
//! when the pointer leaves the container (a drag can overshoot); queued moves coalesce.

use crate::event::{push_event, EventValue, InputKind, NativeEvent};
use crate::{gpui, SharedRuntime};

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
                // has a listener per paint, and the native test context shows it can be.
                let pressed = down_runtime
                    .pointer_held
                    .lock()
                    .map(|mut held| held.insert(down_key.clone()))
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
        .map(|held| held.contains(key))
        .unwrap_or(false)
}

fn release(runtime: &SharedRuntime, key: &(u64, String)) -> bool {
    runtime
        .pointer_held
        .lock()
        .map(|mut held| held.remove(key))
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
    let x = f32::from(position.x - bounds.origin.x) as f64;
    let y = f32::from(position.y - bounds.origin.y) as f64;
    let w = f32::from(bounds.size.width) as f64;
    let h = f32::from(bounds.size.height) as f64;
    let _ = push_event(
        runtime,
        NativeEvent::Input {
            kind: InputKind::Pointer,
            window_id,
            event: event.to_string(),
            value: Some(EventValue::Numbers(vec![phase, x, y, w, h])),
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
        } if values.first() == Some(&1.0) => Some((*window_id, event.as_str())),
        _ => None,
    }
}
