use crate::*;

#[cfg(all(feature = "real-gpui", feature = "components"))]
#[allow(clippy::too_many_arguments)]
pub(crate) fn attach_accessible_action_target(
    element: gpui::Stateful<gpui::Div>,
    test_id: String,
    event: String,
    accessibility: super::AccessibilitySemantics,
    runtime: SharedRuntime,
    window_id: u64,
    focus: gpui::FocusHandle,
    cx: &gpui::App,
) -> gpui::Stateful<gpui::Div> {
    use gpui::{AccessibleAction, InteractiveElement, StatefulInteractiveElement};

    let enabled = !accessibility.disabled;
    let mut element = super::apply_accessibility_semantics(element, accessibility);
    element = element
        .debug_selector(|| test_id.clone())
        .accessibility_id(test_id.clone());
    let focus = focus.tab_stop(enabled);
    if enabled {
        if let Ok(mut handles) = runtime.focus_handles.lock() {
            handles.insert((window_id, test_id), focus.clone());
        }
        element = element.track_focus(&focus);

        let keyboard_runtime = runtime.clone();
        let keyboard_event = event.clone();
        element = element
            .key_context(crate::element::ACTIVATABLE_CONTEXT)
            .tab_index(0)
            .focus_visible(super::state_style::focus_ring(cx))
            .on_key_down(move |key, _window, cx| {
                if matches!(key.keystroke.key.as_str(), "enter" | "space") {
                    emit_click_event(&keyboard_runtime, window_id, &keyboard_event);
                    cx.stop_propagation();
                }
            })
            .on_a11y_action(AccessibleAction::Click, move |_data, _window, _cx| {
                emit_click_event(&runtime, window_id, &event);
            });
    }

    element
}

#[cfg(feature = "real-gpui")]
#[allow(clippy::too_many_arguments)]
pub(crate) fn apply_click_event(
    element: gpui::Div,
    element_id: String,
    accessibility_id: Option<String>,
    event: Option<String>,
    accessibility: super::AccessibilitySemantics,
    runtime: SharedRuntime,
    window_id: u64,
    motion: super::ContainerMotion,
    window_control: Option<String>,
    item_drag_source: Option<super::item_drag::ItemDragSource>,
    press: super::state_style::PressStates,
) -> gpui::AnyElement {
    use gpui::{AccessibleAction, InteractiveElement, StatefulInteractiveElement};

    let debug_selector = element_id.clone();
    let element_id = if event.is_some() {
        format!("gpui-elixir-click-{window_id}-{element_id}")
    } else {
        element_id
    };
    let element = element.debug_selector(|| debug_selector).id(element_id);
    let element = super::state_style::apply_press_states(element, press);
    // An element the app gave an id is found by it through accessibility (UI Automation's
    // AutomationId, macOS's AXIdentifier) too.
    let element = match accessibility_id {
        Some(id) => element.accessibility_id(id),
        None => element,
    };
    let element = super::apply_window_control(element, window_control, runtime.clone(), window_id);
    let element = match item_drag_source {
        Some(source) => {
            super::item_drag::apply_item_drag_source(element, source, runtime.clone(), window_id)
        }
        None => element,
    };

    let element = if let Some(event) = event {
        let enabled = !accessibility.disabled;
        // Clickable list items (selectable cards) are activatable too: they become tab
        // stops, take focus on click (so a focused text field lets go of the keyboard)
        // and answer Enter / Space.
        let activatable = enabled
            && accessibility.role.as_ref().is_some_and(|role| {
                role.is_activatable() || matches!(role, AccessibilityRole::ListItem)
            });
        let element = if activatable {
            let keyboard_runtime = runtime.clone();
            let keyboard_event = event.clone();
            element
                // Its focus ring is `state_style::apply_states`'s, which the author's
                // `focus-visible` style replaces.
                .key_context(crate::element::ACTIVATABLE_CONTEXT)
                .tab_index(0)
                .on_key_down(move |key, _window, cx| {
                    if matches!(key.keystroke.key.as_str(), "enter" | "space") {
                        emit_click_event(&keyboard_runtime, window_id, &keyboard_event);
                        cx.stop_propagation();
                    }
                })
        } else {
            element
        };
        let pointer_runtime = runtime.clone();
        let pointer_event = event.clone();
        // A button clicked with the mouse doesn't keep the keyboard: a focused text field
        // has let go of it all the same, and the window's own Space / Enter shortcuts keep
        // working. Tab still focuses the button, and then Enter / Space press it. Selectable
        // list items keep their focus for the list's own keys.
        let release_focus = activatable
            && !accessibility
                .role
                .as_ref()
                .is_some_and(|role| matches!(role, AccessibilityRole::ListItem));

        if enabled {
            element
                .on_click(move |click, window, cx| {
                    // As phx-click in LiveView, only the innermost clickable element under
                    // the pointer handles a click: a button in a clickable row doesn't
                    // click the row too. The inspector's `at` reports the same element.
                    cx.stop_propagation();
                    // Enter and Space already clicked it on key down (above); gpui's own
                    // keyboard click on their release would click it a second time.
                    if activatable && click.is_keyboard() {
                        return;
                    }
                    emit_click_event_with_modifiers(
                        &pointer_runtime,
                        window_id,
                        &pointer_event,
                        crate::event::click_modifiers(&click.modifiers()),
                    );
                    if release_focus && !click.is_keyboard() {
                        window.blur(cx);
                    }
                })
                .on_a11y_action(AccessibleAction::Click, move |_data, _window, _cx| {
                    emit_click_event(&runtime, window_id, &event);
                })
        } else {
            element
        }
    } else {
        element
    };
    super::apply_container_motion(element, motion, accessibility)
}

#[cfg(feature = "real-gpui")]
pub(crate) fn emit_click_event(runtime: &SharedRuntime, window_id: u64, event: &str) {
    emit_click_event_with_modifiers(runtime, window_id, event, Vec::new());
}

#[cfg(feature = "real-gpui")]
pub(crate) fn emit_click_event_with_modifiers(
    runtime: &SharedRuntime,
    window_id: u64,
    event: &str,
    modifiers: Vec<String>,
) {
    let _ = push_event(
        runtime,
        NativeEvent::Click {
            window_id,
            event: event.to_string(),
            modifiers,
        },
    );
}

#[cfg(feature = "real-gpui")]
pub(crate) fn apply_input_events(
    element: gpui::Div,
    input_id: String,
    keydown: Option<String>,
    keyup: Option<String>,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::AnyElement {
    use gpui::{InteractiveElement, IntoElement};

    // The text field inside takes focus (and is the Tab stop); its key events pass through
    // here on their way up.
    let mut element = element.key_context("GPUIInput").id(input_id);

    if let Some(event) = keydown {
        let runtime = runtime.clone();
        element = element.on_key_down(move |key_event, _window, _cx| {
            let value = key_event
                .keystroke
                .key_char
                .clone()
                .or_else(|| Some(key_event.keystroke.key.clone()))
                .map(EventValue::String);

            let _ = push_event(
                &runtime,
                NativeEvent::Input {
                    kind: InputKind::KeyDown,
                    window_id,
                    event: event.clone(),
                    value,
                    masked: false,
                },
            );
        });
    }

    // A plain Enter the field didn't take is nobody else's: unhandled, an injected one would
    // be typed as a line break.
    element = element.on_key_down(|key_event, _window, cx| {
        let keystroke = &key_event.keystroke;
        if keystroke.key == "enter" && keystroke.modifiers.is_subset_of(&gpui::Modifiers::shift()) {
            cx.stop_propagation();
        }
    });

    if let Some(event) = keyup {
        element = element.on_key_up(move |key_event, _window, _cx| {
            let value = key_event
                .keystroke
                .key_char
                .clone()
                .or_else(|| Some(key_event.keystroke.key.clone()))
                .map(EventValue::String);

            let _ = push_event(
                &runtime,
                NativeEvent::Input {
                    kind: InputKind::KeyUp,
                    window_id,
                    event: event.clone(),
                    value,
                    masked: false,
                },
            );
        });
    }

    element.into_any_element()
}

#[cfg(all(test, feature = "real-gpui"))]
mod tests {
    use super::emit_click_event;
    use crate::{event::NativeEvent, runtime::RuntimeState, AccessibilityRole};
    use std::sync::Arc;

    #[test]
    fn accessible_action_attachment_uses_the_shared_click_event_path() {
        let runtime = Arc::new(RuntimeState::new());
        emit_click_event(&runtime, 9, "open-settings");

        let events = runtime.events.lock().expect("event queue");
        assert!(matches!(
            events.as_slice(),
            [NativeEvent::Click { window_id: 9, event, modifiers }]
                if event == "open-settings" && modifiers.is_empty()
        ));
    }

    #[test]
    fn generated_role_policy_only_tab_stops_simple_activation_controls() {
        for role in [
            AccessibilityRole::Button,
            AccessibilityRole::Checkbox,
            AccessibilityRole::Link,
            AccessibilityRole::Radio,
            AccessibilityRole::Switch,
        ] {
            assert!(role.is_activatable());
        }

        for role in [
            AccessibilityRole::Group,
            AccessibilityRole::List,
            AccessibilityRole::TabList,
            AccessibilityRole::Tree,
            AccessibilityRole::Slider,
        ] {
            assert!(!role.is_activatable());
        }
    }

    #[test]
    fn pointer_and_accessible_activation_share_the_same_native_event_path() {
        let runtime = Arc::new(RuntimeState::new());

        emit_click_event(&runtime, 7, "toggle");
        emit_click_event(&runtime, 7, "toggle");

        let events = runtime.events.lock().expect("event queue");
        assert_eq!(events.len(), 2);
        for event in events.iter() {
            assert!(matches!(
                event,
                NativeEvent::Click { window_id: 7, event, .. } if event == "toggle"
            ));
        }
    }
}

/// The last bounds each `phx-bounds-change` observer reported, per window, so an
/// observer only emits when its geometry changes. Observers that stop painting are
/// retired a frame later and closed windows are dropped, so the cache holds only
/// the live observers however many distinct ids a window has ever shown.
#[cfg(feature = "real-gpui")]
#[derive(Default)]
pub(crate) struct BoundsCache {
    windows: std::collections::HashMap<u64, WindowBounds>,
}

#[cfg(feature = "real-gpui")]
#[derive(Default)]
struct WindowBounds {
    generation: u64,
    entries: std::collections::HashMap<String, (u64, crate::event::ElementBoundsGeometry)>,
}

#[cfg(feature = "real-gpui")]
impl BoundsCache {
    /// Starts a window frame. Observers report while painting, after the root
    /// renders, so the previous frame's entries stay for deduplication and only
    /// ids missing for a whole frame are retired.
    pub(crate) fn begin_frame(&mut self, window_id: u64) {
        let window = self.windows.entry(window_id).or_default();
        window.generation += 1;
        let generation = window.generation;
        window
            .entries
            .retain(|_, (seen, _)| *seen + 1 >= generation);
    }

    /// Records `value` and reports whether it differs from what was last reported.
    pub(crate) fn observe(
        &mut self,
        window_id: u64,
        value: &crate::event::ElementBoundsGeometry,
    ) -> bool {
        let window = self.windows.entry(window_id).or_default();
        let generation = window.generation;
        match window.entries.get_mut(&value.id) {
            Some((seen, previous)) => {
                *seen = generation;
                if previous == value {
                    false
                } else {
                    *previous = value.clone();
                    true
                }
            }
            None => {
                window
                    .entries
                    .insert(value.id.clone(), (generation, value.clone()));
                true
            }
        }
    }

    pub(crate) fn forget_window(&mut self, window_id: u64) {
        self.windows.remove(&window_id);
    }

    #[cfg(test)]
    fn len(&self, window_id: u64) -> usize {
        self.windows
            .get(&window_id)
            .map_or(0, |window| window.entries.len())
    }
}

#[cfg(all(test, feature = "real-gpui"))]
mod bounds_cache_tests {
    use super::BoundsCache;
    use crate::event::ElementBoundsGeometry;

    fn bounds(id: &str) -> ElementBoundsGeometry {
        ElementBoundsGeometry {
            id: id.to_string(),
            x: 0.0,
            y: 0.0,
            width: 20.0,
            height: 20.0,
            coordinate_space: crate::ui_scale::APP_COORDINATE_SPACE.to_string(),
        }
    }

    #[test]
    fn reports_and_deduplicates_beyond_256_observers() {
        let mut cache = BoundsCache::default();
        cache.begin_frame(1);
        for index in 0..1024 {
            assert!(cache.observe(1, &bounds(&format!("row-{index}"))));
        }
        cache.begin_frame(1);
        for index in 0..1024 {
            assert!(!cache.observe(1, &bounds(&format!("row-{index}"))));
        }
        assert!(cache.observe(1, &bounds("new-sidebar")));
        let mut moved = bounds("row-0");
        moved.y = 30.0;
        assert!(cache.observe(1, &moved));
    }

    #[test]
    fn retires_removed_observers_and_closed_windows() {
        let mut cache = BoundsCache::default();
        for generation in 0..100 {
            cache.begin_frame(1);
            assert!(cache.observe(1, &bounds("stable")) == (generation == 0));
            assert!(cache.observe(1, &bounds(&format!("transient-{generation}"))));
        }
        cache.begin_frame(1);
        assert!(cache.len(1) <= 2, "retired ids must be pruned");
        assert!(!cache.observe(1, &bounds("stable")));

        cache.begin_frame(2);
        assert!(cache.observe(2, &bounds("stable")));
        cache.forget_window(2);
        assert_eq!(cache.len(2), 0);
        assert!(
            cache.observe(2, &bounds("stable")),
            "a reopened window reports again"
        );
    }
}
