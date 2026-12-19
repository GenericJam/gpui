use crate::{atoms, SharedRuntime};
#[cfg(feature = "components")]
use crate::{TextPosition, TextSelection, TextTransaction};
#[cfg(feature = "components")]
use rustler::NifMap;
use rustler::{Atom, Encoder, Env, NifResult, Term};

include!("generated/event_geometry.rs");

#[cfg(feature = "components")]
use crate::element::component::display::FileDialogResult;

include!("generated/events.rs");

include!("generated/event_payloads.rs");

include!("generated/event_contract.rs");
/// Pointer modifiers reported with a click, in canonical order. `primary` is
/// Command on macOS and Control elsewhere; `ctrl` is reported only where it is
/// not the primary modifier.
#[cfg(feature = "real-gpui")]
pub(crate) fn click_modifiers(modifiers: &crate::gpui::Modifiers) -> Vec<String> {
    let primary = modifiers.secondary();
    let ctrl = modifiers.control && cfg!(target_os = "macos");
    [
        (primary, "primary"),
        (ctrl, "ctrl"),
        (modifiers.alt, "alt"),
        (modifiers.shift, "shift"),
    ]
    .into_iter()
    .filter(|(held, _name)| *held)
    .map(|(_held, name)| name.to_string())
    .collect()
}

pub(crate) fn encode_click_event<'a>(
    env: Env<'a>,
    window_id: u64,
    event: String,
    modifiers: Vec<String>,
) -> NifResult<Term<'a>> {
    if modifiers.is_empty() {
        return encode_named_event(env, atoms::click(), window_id, event);
    }

    let modifiers = modifiers
        .iter()
        .map(|name| Atom::from_str(env, name).map(|atom| atom.to_term(env)))
        .collect::<NifResult<Vec<_>>>()?;
    let value = encode_event_map(
        env,
        vec![(Atom::from_str(env, "modifiers")?, modifiers.encode(env))],
    )?;
    encode_value_event(env, atoms::click(), window_id, event, value)
}

/// A window command; one the key's auto-repeat sent (the shortcut's key held down) carries
/// `value: %{repeat: true}`.
pub(crate) fn encode_command_event<'a>(
    env: Env<'a>,
    window_id: u64,
    event: String,
    repeat: bool,
) -> NifResult<Term<'a>> {
    if !repeat {
        return encode_named_event(env, atoms::command(), window_id, event);
    }

    let value = encode_event_map(
        env,
        vec![(Atom::from_str(env, "repeat")?, true.encode(env))],
    )?;
    encode_value_event(env, atoms::command(), window_id, event, value)
}

#[cfg(feature = "real-gpui")]
pub(crate) fn encode_window_appearance_event<'a>(
    env: Env<'a>,
    window_id: u64,
    dark: bool,
) -> NifResult<Term<'a>> {
    let mode = Atom::from_str(env, if dark { "dark" } else { "light" })?;
    encode_event_map(
        env,
        vec![
            (
                atoms::type_atom(),
                Atom::from_str(env, "window_appearance")?.to_term(env),
            ),
            (atoms::window_id(), window_id.encode(env)),
            (atoms::value(), mode.to_term(env)),
        ],
    )
}

/// `%{type: :window_state, window_id:, value: %{minimized:, maximized:, fullscreen:,
/// display:, scale:}}`: the window's state after the window system changed it.
#[cfg(feature = "real-gpui")]
pub(crate) fn encode_window_state_event<'a>(
    env: Env<'a>,
    window_id: u64,
    minimized: Option<bool>,
    maximized: bool,
    fullscreen: bool,
    display: Option<u64>,
    scale: f64,
) -> NifResult<Term<'a>> {
    let value = encode_event_map(
        env,
        vec![
            (Atom::from_str(env, "minimized")?, minimized.encode(env)),
            (Atom::from_str(env, "maximized")?, maximized.encode(env)),
            (Atom::from_str(env, "fullscreen")?, fullscreen.encode(env)),
            (Atom::from_str(env, "display")?, display.encode(env)),
            (Atom::from_str(env, "scale")?, scale.encode(env)),
        ],
    )?;
    encode_event_map(
        env,
        vec![
            (
                atoms::type_atom(),
                Atom::from_str(env, "window_state")?.to_term(env),
            ),
            (atoms::window_id(), window_id.encode(env)),
            (atoms::value(), value),
        ],
    )
}

pub(crate) fn push_event(runtime: &SharedRuntime, event: NativeEvent) -> NifResult<()> {
    push_event_sequenced(runtime, event).map(|_sequence| ())
}

/// Queues `event` for the view and returns its sequence number: a rendered tree
/// carrying a sequence at least this was drawn after the view handled the event.
pub(crate) fn push_event_sequenced(runtime: &SharedRuntime, event: NativeEvent) -> NifResult<u64> {
    let mut events = runtime
        .events
        .lock()
        .map_err(|_| rustler::Error::Term(Box::new("runtime_lock_failed")))?;

    #[cfg(feature = "components")]
    if let NativeEvent::Transfer {
        kind: InputKind::DragMove,
        window_id,
        value,
        ..
    } = &event
    {
        if let Some(pending) = events.iter_mut().rev().find(|pending| {
            matches!(
                pending,
                NativeEvent::Transfer {
                    kind: InputKind::DragMove,
                    window_id: pending_window_id,
                    value: pending_value,
                    ..
                } if pending_window_id == window_id
                    && pending_value.session_id == value.session_id
                    && pending_value.target_id == value.target_id
            )
        }) {
            *pending = event;
            return Ok(runtime.next_event_sequence());
        }
    }

    // A pointer move replaces a queued move of the same pointer: the view only needs the latest.
    #[cfg(feature = "real-gpui")]
    if let Some(key) = crate::element::pointer::is_move(&event) {
        if let Some(last) = events.last_mut() {
            if crate::element::pointer::is_move(last) == Some(key) {
                *last = event;
                return Ok(runtime.next_event_sequence());
            }
        }
    }

    events.push(event);

    Ok(runtime.next_event_sequence())
}

#[cfg(feature = "components")]
fn encode_file_dialog_result(
    env: Env,
    operation_id: u64,
    result: FileDialogResult,
) -> NifResult<Term> {
    match result {
        FileDialogResult::Selected { name, data } => {
            let size = data.len() as u64;
            let mut binary = rustler::OwnedBinary::new(data.len())
                .ok_or_else(|| rustler::Error::Term(Box::new("file_allocation_failed")))?;
            binary.as_mut_slice().copy_from_slice(&data);

            encode_file_dialog_selected(
                env,
                operation_id,
                name,
                size,
                binary.release(env).encode(env),
            )
        }
        FileDialogResult::Cancelled => encode_file_dialog_cancelled(env, operation_id),
        FileDialogResult::Error(reason) => encode_file_dialog_error(env, operation_id, reason),
    }
}

fn encode_event_map<'a>(env: Env<'a>, entries: Vec<(Atom, Term<'a>)>) -> NifResult<Term<'a>> {
    let keys = entries
        .iter()
        .map(|(key, _value)| key.to_term(env))
        .collect::<Vec<_>>();
    let values = entries
        .into_iter()
        .map(|(_key, value)| value)
        .collect::<Vec<_>>();

    Term::map_from_term_arrays(env, &keys, &values)
}

#[cfg(all(test, feature = "components"))]
mod tests {
    use super::*;

    fn movement(session_id: u64, target_id: &str, x: f64) -> NativeEvent {
        NativeEvent::Transfer {
            kind: InputKind::DragMove,
            window_id: 7,
            event: "move".to_string(),
            value: TransferEventValue {
                session_id,
                target_id: target_id.to_string(),
                x,
                y: 2.0,
                coordinate_space: crate::ui_scale::APP_COORDINATE_SPACE.to_string(),
                payload: None,
            },
        }
    }

    #[test]
    fn coalesces_latest_drag_movement_per_session_and_target() {
        let runtime = std::sync::Arc::new(crate::runtime::RuntimeState::new());
        push_event(&runtime, movement(10, "left", 1.0)).unwrap();
        push_event(&runtime, movement(10, "left", 3.0)).unwrap();
        push_event(&runtime, movement(11, "left", 4.0)).unwrap();
        push_event(&runtime, movement(10, "right", 5.0)).unwrap();

        let events = runtime.events.lock().unwrap();
        assert_eq!(events.len(), 3);
        assert!(matches!(
            &events[0],
            NativeEvent::Transfer { value, .. } if value.session_id == 10
                && value.target_id == "left" && value.x == 3.0
        ));
    }

    #[test]
    fn terminal_transfer_facts_are_not_coalesced() {
        let runtime = std::sync::Arc::new(crate::runtime::RuntimeState::new());
        push_event(&runtime, movement(10, "target", 1.0)).unwrap();
        push_event(
            &runtime,
            NativeEvent::Transfer {
                kind: InputKind::DragLeave,
                window_id: 7,
                event: "leave".to_string(),
                value: TransferEventValue {
                    session_id: 10,
                    target_id: "target".to_string(),
                    x: 2.0,
                    y: 2.0,
                    coordinate_space: crate::ui_scale::APP_COORDINATE_SPACE.to_string(),
                    payload: None,
                },
            },
        )
        .unwrap();

        assert_eq!(runtime.events.lock().unwrap().len(), 2);
    }
}
