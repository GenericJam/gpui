#[cfg(not(feature = "components"))]
use super::render_component_fallback;
#[cfg(feature = "components")]
use super::{
    apply_component_styles, component_input_height, constrain_full_size_component,
    forward_component_width,
};
#[cfg(feature = "components")]
use crate::element::component_registry::{
    filter_options, ComponentCombobox, ComponentInput, ComponentSelect, InputLines,
    NativeComboboxDelegate, NativeSelectOption, OptionRecorder, SharedEvent, SharedQuery,
};
#[cfg(feature = "components")]
use crate::element::controlled::{ControlledBinding, SharedBinding};
#[cfg(not(feature = "components"))]
use crate::InputNode;
use crate::{
    gpui, ComboboxComponentNode, ElementRenderContext, InputComponentNode, SelectComponentNode,
};
#[cfg(feature = "components")]
use crate::{RadioOptionNode, SelectOptionNode};
#[cfg(feature = "components")]
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};

#[cfg(feature = "components")]
#[derive(Debug, PartialEq)]
struct InputAccessibility {
    label: String,
    role: gpui::Role,
    value: Option<String>,
    placeholder: Option<String>,
}

#[cfg(feature = "components")]
fn input_accessibility(
    label: String,
    value: String,
    placeholder: Option<String>,
    masked: bool,
    multiline: bool,
) -> InputAccessibility {
    InputAccessibility {
        label,
        role: if masked {
            gpui::Role::PasswordInput
        } else if multiline {
            gpui::Role::MultilineTextInput
        } else {
            gpui::Role::TextInput
        },
        value: (!masked).then_some(value),
        placeholder,
    }
}

#[cfg(feature = "components")]
#[derive(Debug, PartialEq)]
struct ChoiceAccessibility {
    label: String,
    value: Option<String>,
    placeholder: Option<String>,
}

#[cfg(feature = "components")]
fn choice_accessibility(
    label: String,
    value: Option<&str>,
    placeholder: Option<String>,
    options: &[NativeSelectOption],
) -> ChoiceAccessibility {
    ChoiceAccessibility {
        label,
        value: selected_choice_label(value, options),
        placeholder,
    }
}

#[cfg(feature = "components")]
fn selected_choice_label(value: Option<&str>, options: &[NativeSelectOption]) -> Option<String> {
    value.and_then(|value| {
        options
            .iter()
            .find(|option| option.value == value)
            .map(|option| option.label.to_string())
    })
}

#[cfg(feature = "components")]
pub(crate) fn render_input_component(
    _element_id: usize,
    node: InputComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::{push_event, push_event_sequenced, EventValue, InputKind, NativeEvent};
    use gpui::{
        AppContext, Focusable, InteractiveElement, IntoElement, ParentElement,
        StatefulInteractiveElement, Styled,
    };
    use gpui_component::{
        input::{Enter, Input, InputEvent, InputState},
        Sizable,
    };

    let component_height = component_input_height(node.size.as_deref(), node.style.height);
    let lines = node.multiline.then(|| InputLines {
        min: node.min_lines as usize,
        max: node.max_lines.max(node.min_lines) as usize,
        // A field that takes no line break submits on Enter whatever its policy.
        submit_on_enter: !node.newlines || node.submit_policy.as_deref() != Some("newline"),
        newlines: node.newlines,
    });
    let accessibility = input_accessibility(
        node.label.clone(),
        node.value.clone(),
        node.placeholder.clone(),
        node.masked,
        lines.is_some(),
    );

    // An input's line mode is fixed when its state is made: a change makes it anew (and
    // its focus observers with it), keeping its focus without telling the view.
    let previous = context
        .components
        .input_mut(&node.id)
        .filter(|input| input.lines != lines)
        .map(|input| {
            let focused = input
                .state
                .focus_handle(context.cx)
                .is_focused(context.window);
            (input.focus_request, focused)
        });
    let remade = previous.is_some();
    if remade {
        if let Ok(mut observers) = context.runtime.focus_observers.lock() {
            observers.remove(&(context.window_id, node.id.clone()));
        }
    }
    let created = context.components.input_mut(&node.id).is_none();
    if remade || created {
        let state = context.cx.new(|cx| {
            let mut state = InputState::new(context.window, cx);
            if let Some(lines) = lines {
                state = state
                    .auto_grow(lines.min, lines.max)
                    .submit_on_enter(lines.submit_on_enter);
            }
            state = state
                .default_value(node.value.clone())
                .placeholder(node.placeholder.clone().unwrap_or_default());
            if node.masked {
                state = state.masked(true);
            }
            state
        });
        let binding: SharedBinding<String> = Arc::new(Mutex::new(ControlledBinding::new(
            node.change.clone(),
            node.value.clone(),
        )));
        let submit_event: SharedEvent = Arc::new(Mutex::new(node.submit.clone()));
        let masked = Arc::new(AtomicBool::new(node.masked));
        let runtime = context.runtime.clone();
        let runtime_for_subscription = runtime.clone();
        let window_id = context.window_id;
        let event_binding = binding.clone();
        let event_submit = submit_event.clone();
        let event_masked = masked.clone();
        let field_id = node.id.clone();
        let subscription = context.cx.subscribe_in(
            &state,
            context.window,
            move |_root, state, event: &InputEvent, window, cx| {
                let value = state.read(cx).value().to_string();
                let is_masked = event_masked.load(Ordering::Acquire);

                match event {
                    InputEvent::Change => {
                        if !is_masked {
                            publish_input_value(
                                &runtime_for_subscription,
                                window_id,
                                &field_id,
                                &value,
                            );
                        }
                        // The view's own value, set by a render, is no edit to report.
                        let event = event_binding
                            .lock()
                            .ok()
                            .filter(|binding| !binding.is_confirmed(&value))
                            .and_then(|binding| binding.event.clone());
                        let Some(event) = event else {
                            return;
                        };
                        // Pasted or dropped line breaks in a field that takes none: the
                        // edit with spaces instead follows as its own change.
                        if let Some(flat) = InputLines::flattened(lines, &value) {
                            state.update(cx, |state, cx| {
                                replace_input_value(state, &flat, window, cx)
                            });
                            return;
                        }
                        let sequence = push_event_sequenced(
                            &runtime_for_subscription,
                            NativeEvent::Input {
                                kind: InputKind::Change,
                                window_id,
                                event,
                                value: Some(EventValue::String(value.clone())),
                                masked: is_masked,
                            },
                        );
                        if let (Ok(sequence), Ok(mut binding)) = (sequence, event_binding.lock()) {
                            binding.push_pending(value, sequence);
                        }
                    }
                    // A multi-line input's Enter that inserted a newline submits nothing.
                    InputEvent::PressEnter { shift, .. } if InputLines::submits(lines, *shift) => {
                        let event = event_submit.lock().ok().and_then(|event| event.clone());
                        if let Some(event) = event {
                            let _ = push_event(
                                &runtime_for_subscription,
                                NativeEvent::Input {
                                    kind: InputKind::Submit,
                                    window_id,
                                    event,
                                    value: Some(EventValue::String(value)),
                                    masked: is_masked,
                                },
                            );
                        }
                    }
                    InputEvent::PressEnter { .. } | InputEvent::Focus | InputEvent::Blur => {}
                }
            },
        );

        let input_id = node.id.clone();
        let focus_event = node.focus.clone();
        let blur_event = node.blur.clone();
        let runtime_for_focus = runtime.clone();
        let focus_handle = state.focus_handle(context.cx);
        if let Ok(mut bindings) = runtime_for_focus.focus_bindings.lock() {
            bindings.insert((window_id, input_id.clone()), (focus_event, blur_event));
        }
        let install_focus = runtime_for_focus
            .focus_observers
            .lock()
            .map(|mut observers| observers.insert((window_id, input_id.clone())))
            .unwrap_or(false);
        if previous.is_some_and(|(_request, focused)| focused) {
            if let Ok(mut refocusing) = runtime_for_focus.refocusing.lock() {
                refocusing.insert((window_id, input_id.clone()));
            }
            // In this frame, before its predecessor's focus is found lost.
            context.window.focus(&focus_handle, context.cx);
        }
        if install_focus {
            crate::element::install_focus_observers(
                focus_handle,
                input_id,
                runtime_for_focus,
                window_id,
                context.window,
                context.cx,
            );
        }
        context.components.insert_input(
            &node.id,
            ComponentInput {
                lines,
                state,
                binding,
                submit_event,
                focus_request: previous.map_or(0, |(request, _focused)| request),
                placeholder: node.placeholder.clone().unwrap_or_default(),
                masked,
                loading: false,
                composing: false,
                _subscription: subscription,
            },
        );
    }

    let input = context
        .components
        .input_mut(&node.id)
        .expect("component input should exist");
    // `told`: the rendered value is the one the view was last told of. While text is
    // being composed it is older than the field's (marked text isn't reported, as a
    // browser fires no change for it), and the composition stays.
    let (apply_value, told) = input
        .binding
        .lock()
        .map(|mut binding| {
            binding.event = node.change.clone();
            let told = binding.reported() == &node.value;
            (
                binding.reconcile(&node.value, context.acknowledged_events),
                told,
            )
        })
        .unwrap_or((true, false));
    if let Ok(mut submit_event) = input.submit_event.lock() {
        *submit_event = node.submit.clone();
    }
    if let Ok(mut bindings) = context.runtime.focus_bindings.lock() {
        bindings.insert(
            (context.window_id, node.id.clone()),
            (node.focus.clone(), node.blur.clone()),
        );
    }
    let request_focus = input.focus_request != node.focus_request;
    input.focus_request = node.focus_request;
    // What the field shows, for the inspector and the recorder (`text_fields`).
    // Masked inputs are never published to `input_values`.
    let value_key = input_value_key(context.window_id, &context.id_namespace, &node.id);
    if !node.masked {
        context.active_input_ids.insert(value_key.clone());
    } else if let Ok(mut values) = context.runtime.input_values.lock() {
        values.remove(&value_key);
    }
    if let Ok(mut fields) = context.runtime.text_fields.lock() {
        fields.insert(
            (context.window_id, node.id.clone()),
            (value_key, node.masked),
        );
    }
    let current_value = input.state.read(context.cx).value();
    let composing = input.state.update(context.cx, |state, cx| {
        gpui::EntityInputHandler::marked_text_range(state, context.window, cx).is_some()
    });
    // Marked text changes no value the view hears of: what the field shows while (and
    // right after) composing is noted here.
    if !node.masked && (remade || created || composing || input.composing) {
        publish_input_value(
            &context.runtime,
            context.window_id,
            &node.id,
            &current_value,
        );
    }
    input.composing = composing;
    if apply_value && !(composing && told) && current_value.as_ref() != node.value {
        // While typing, only what the view changed is replaced: the caret and the undo
        // history stay. Otherwise the value is set anew, scrolled to its start.
        let focused = input
            .state
            .focus_handle(context.cx)
            .is_focused(context.window);
        input.state.update(context.cx, |state, cx| {
            if focused {
                replace_input_value(state, &node.value, context.window, cx)
            } else {
                state.set_value(node.value.clone(), context.window, cx)
            }
        });
        // `set_value` reports no change: note what the field shows now.
        if !node.masked {
            let shown = input.state.read(context.cx).value();
            publish_input_value(&context.runtime, context.window_id, &node.id, &shown);
        }
    }

    let placeholder = node.placeholder.unwrap_or_default();
    if input.placeholder != placeholder {
        input.placeholder = placeholder.clone();
        input.state.update(context.cx, |state, cx| {
            state.set_placeholder(placeholder, context.window, cx)
        });
    }
    if input.masked.load(Ordering::Acquire) != node.masked {
        input.masked.store(node.masked, Ordering::Release);
        input.state.update(context.cx, |state, cx| {
            state.set_masked(node.masked, context.window, cx)
        });
        if !node.masked {
            let shown = input.state.read(context.cx).value();
            publish_input_value(&context.runtime, context.window_id, &node.id, &shown);
        }
    }
    if input.loading != node.loading {
        input.loading = node.loading;
        input.state.update(context.cx, |state, cx| {
            state.set_loading(node.loading, context.window, cx)
        });
    }

    let accessibility_value = accessibility
        .value
        .as_ref()
        .map(|_value| input.state.read(context.cx).value().to_string());
    let focus_handle = input.state.focus_handle(context.cx);
    // Registered under its id, so the inspector can focus it and report whether it is.
    if let Ok(mut handles) = context.runtime.focus_handles.lock() {
        handles.insert((context.window_id, node.id.clone()), focus_handle.clone());
    }
    if request_focus && node.focus_request > 0 {
        crate::element::focus_after_frame(focus_handle.clone(), context.window, context.cx);
    }
    let mut element = Input::new(&input.state)
        .role(gpui::Role::GenericContainer)
        .disabled(node.disabled)
        .cleanable(node.cleanable);
    element = match node.size.as_deref() {
        Some("xs") => element.xsmall(),
        Some("sm") => element.small(),
        Some("lg") => element.large(),
        _ => element,
    };
    if node.masked {
        element = element.mask_toggle();
    }

    let selector = node.id.clone();
    let mut accessible_element = gpui::div()
        .id(format!("input-accessibility-{}", node.id))
        .accessibility_id(node.id.clone())
        .debug_selector(move || selector)
        .role(accessibility.role)
        .aria_label(accessibility.label)
        .track_focus(&focus_handle.tab_stop(!node.disabled))
        .on_key_down(|event, _window, cx| {
            if event.keystroke.key == "enter" {
                cx.stop_propagation();
            }
        })
        .flex()
        .w_full();
    // A field that takes no line breaks submits on Shift+Enter too, before the input
    // would insert one.
    if InputLines::shift_enter_submits(lines) {
        let state = input.state.clone();
        accessible_element =
            accessible_element.capture_action(move |action: &Enter, _window, cx| {
                if action.shift {
                    cx.stop_propagation();
                    state.update(cx, |_state, cx| {
                        cx.emit(InputEvent::PressEnter {
                            secondary: action.secondary,
                            shift: true,
                        })
                    });
                }
            });
    }
    // A multi-line input is as tall as its lines; a single-line one as its size.
    if lines.is_none() {
        accessible_element = accessible_element.h(gpui::px(component_height));
    }
    if let Some(value) = accessibility_value {
        accessible_element = accessible_element.aria_value(value);
    }
    let text_runs = if context.window.is_a11y_active()
        && !node.masked
        && gpui_component::input::is_exposed_text_input_role(accessibility.role)
    {
        input.state.read(context.cx).a11y_text_runs()
    } else {
        None
    };
    if let Some(text_runs) = text_runs {
        let run_ids = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
        let run_ids_for_children = run_ids.clone();
        let state_for_selection = input.state.clone();
        let disabled = node.disabled;
        accessible_element = accessible_element
            .a11y_synthetic_children(move |builder| {
                if disabled {
                    builder.parent_node().set_disabled();
                }
                *run_ids_for_children.borrow_mut() = text_runs.write_to(builder);
            })
            .on_a11y_action(
                gpui::accesskit::Action::SetTextSelection,
                move |data, _window, cx| {
                    if let Some(gpui::accesskit::ActionData::SetTextSelection(selection)) = data {
                        let run_ids = run_ids.borrow();
                        state_for_selection.update(cx, |state, cx| {
                            state.set_a11y_text_selection(selection, &run_ids, cx);
                        });
                    }
                },
            );
        if !node.disabled {
            let state_for_value = input.state.clone();
            accessible_element = accessible_element.on_a11y_action(
                gpui::accesskit::Action::SetValue,
                move |data, window, cx| {
                    if let Some(gpui::accesskit::ActionData::Value(value)) = data {
                        state_for_value.update(cx, |state, cx| {
                            state.set_a11y_value(value.to_string(), window, cx);
                        });
                    }
                },
            );
        }
    } else if node.disabled {
        // Masked or not-yet-shaped text has no TextRun writer to mark the outer node.
        accessible_element = accessible_element.a11y_synthetic_children(|builder| {
            builder.parent_node().set_disabled();
        });
    }
    if let Some(placeholder) = accessibility.placeholder {
        accessible_element = accessible_element.aria_placeholder(placeholder);
    }
    let mut style = node.style;
    let accessible_element = forward_component_width(accessible_element, &mut style);

    accessible_element
        .child(apply_component_styles(element, style))
        .into_any_element()
}

/// The `input_values` key of a `UI.input`'s text, rendered in `namespace`.
#[cfg(feature = "components")]
pub(crate) fn input_value_key(window_id: u64, namespace: &str, id: &str) -> String {
    format!("gpui-elixir-input-{window_id}-{namespace}-ui-{id}")
}

/// Notes `value` as what the `UI.input` `id` shows now, unless it is masked.
#[cfg(feature = "components")]
fn publish_input_value(runtime: &crate::SharedRuntime, window_id: u64, id: &str, value: &str) {
    let field = runtime
        .text_fields
        .lock()
        .ok()
        .and_then(|fields| fields.get(&(window_id, id.to_string())).cloned());
    if let (Some((key, masked)), Ok(mut values)) = (field, runtime.input_values.lock()) {
        if masked {
            values.remove(&key);
        } else {
            values.insert(key, value.to_string());
        }
    }
}

/// Turns the input's text into `value` by replacing only what differs, so the caret
/// (moved with the text around it) and the undo history stay.
#[cfg(feature = "components")]
fn replace_input_value(
    state: &mut gpui_component::input::InputState,
    value: &str,
    window: &mut gpui::Window,
    cx: &mut gpui::Context<gpui_component::input::InputState>,
) {
    use gpui::EntityInputHandler;

    // Text being composed is kept as typed: the replacement covers it like any other.
    state.unmark_text(window, cx);
    let current = state.value();
    let (replaced, replacement, selection) =
        gpui_components::controlled::text_edit(&current, value, state.selected_range());
    state.set_selected_range(replaced, cx);
    state.replace(replacement.to_string(), window, cx);
    state.set_selected_range(selection, cx);
}

#[cfg(feature = "components")]
pub(crate) fn render_select_component(
    element_id: usize,
    node: SelectComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::{push_event_sequenced, EventValue, InputKind, NativeEvent};
    use gpui::{
        AppContext, Focusable, InteractiveElement, IntoElement, ParentElement,
        StatefulInteractiveElement, Styled,
    };
    use gpui_component::{
        select::{Select, SelectEvent, SelectState},
        IndexPath, Sizable,
    };

    let component_height = component_input_height(node.size.as_deref(), node.style.height);
    let recorder = context
        .components
        .select_mut(&node.id)
        .map(|select| select.recorder.clone())
        .unwrap_or_else(|| {
            Arc::new(OptionRecorder::new(
                context.runtime.clone(),
                context.window_id,
            ))
        });
    recorder.place(element_id);
    let options = native_choice_options(&node.options, &recorder);
    let mut accessibility = choice_accessibility(
        node.label.clone(),
        node.value.as_deref(),
        node.placeholder.clone(),
        &options,
    );

    if context.components.select_mut(&node.id).is_none() {
        let selected_index = node.value.as_ref().and_then(|value| {
            options
                .iter()
                .position(|option| option.value.as_ref() == value)
                .map(IndexPath::new)
        });
        let state = context
            .cx
            .new(|cx| SelectState::new(options.clone(), selected_index, context.window, cx));
        let binding: SharedBinding<Option<String>> = Arc::new(Mutex::new(ControlledBinding::new(
            node.change.clone(),
            node.value.clone(),
        )));
        let runtime = context.runtime.clone();
        let window_id = context.window_id;
        let event_binding = binding.clone();
        let subscription = context.cx.subscribe_in(
            &state,
            context.window,
            move |_root, _state, event: &SelectEvent<Vec<NativeSelectOption>>, _window, _cx| {
                let SelectEvent::Confirm(value) = event;
                let value = value.as_ref().map(ToString::to_string);
                let event = event_binding
                    .lock()
                    .ok()
                    .and_then(|binding| binding.event.clone());

                if let Some(event) = event {
                    let event_value = value
                        .clone()
                        .map(EventValue::String)
                        .unwrap_or(EventValue::Nil);
                    let sequence = push_event_sequenced(
                        &runtime,
                        NativeEvent::Input {
                            kind: InputKind::Change,
                            window_id,
                            event,
                            value: Some(event_value),
                            masked: false,
                        },
                    );
                    if let (Ok(sequence), Ok(mut binding)) = (sequence, event_binding.lock()) {
                        binding.push_pending(value, sequence);
                    }
                }
            },
        );

        context.components.insert_select(
            &node.id,
            ComponentSelect {
                state,
                binding,
                options: options.clone(),
                recorder,
                _subscription: subscription,
            },
        );
    }

    let select = context
        .components
        .select_mut(&node.id)
        .expect("component select should exist");
    let options_changed = select.options != options;
    if options_changed {
        select.options = options.clone();
        select.state.update(context.cx, |state, cx| {
            state.set_items(options, context.window, cx)
        });
    }

    let apply_value = select
        .binding
        .lock()
        .map(|mut binding| {
            binding.event = node.change.clone();
            binding.reconcile(&node.value, context.acknowledged_events)
        })
        .unwrap_or(true)
        || options_changed;
    let current_value = select
        .state
        .read(context.cx)
        .selected_value()
        .map(ToString::to_string);
    if apply_value && current_value != node.value {
        let value = node.value.clone();
        select.state.update(context.cx, |state, cx| match value {
            Some(value) => state.set_selected_value(&value.into(), context.window, cx),
            None => state.set_selected_index(None, context.window, cx),
        });
    }

    let current_accessibility_value = select
        .state
        .read(context.cx)
        .selected_value()
        .map(ToString::to_string);
    accessibility.value =
        selected_choice_label(current_accessibility_value.as_deref(), &select.options);
    let focus_handle = select.state.focus_handle(context.cx);
    // Registered under its id, so the inspector can focus it and report whether it is.
    if let Ok(mut handles) = context.runtime.focus_handles.lock() {
        handles.insert((context.window_id, node.id.clone()), focus_handle.clone());
    }
    let mut element = Select::new(&select.state)
        .disabled(node.disabled)
        .cleanable(node.cleanable);
    // A list wider than its box, for options longer than the box (0: the box's width).
    if node.menu_width > 0.0 {
        let ui_scale = context.runtime.ui_scale();
        element = element.menu_width(gpui::px(node.menu_width as f32 * ui_scale));
    }
    if let Some(placeholder) = node.placeholder {
        element = element.placeholder(placeholder);
    }
    element = match node.size.as_deref() {
        Some("xs") => element.xsmall(),
        Some("sm") => element.small(),
        Some("lg") => element.large(),
        _ => element,
    };

    let selector = node.id.clone();
    let mut accessible_element = gpui::div()
        .id(format!("select-accessibility-{}", node.id))
        .key_context(crate::element::ACTIVATABLE_CONTEXT)
        .accessibility_id(node.id.clone())
        .debug_selector(move || selector)
        .role(gpui::Role::ComboBox)
        .aria_label(accessibility.label)
        .track_focus(&focus_handle.tab_stop(!node.disabled))
        .flex()
        .h(gpui::px(component_height));
    if let Some(value) = accessibility.value {
        accessible_element = accessible_element.aria_value(value);
    }
    if let Some(placeholder) = accessibility.placeholder {
        accessible_element = accessible_element.aria_placeholder(placeholder);
    }
    let mut style = node.style;
    let accessible_element = forward_component_width(accessible_element, &mut style);

    accessible_element
        .child(apply_component_styles(element, style))
        .into_any_element()
}

#[cfg(feature = "components")]
pub(crate) fn render_combobox_component(
    node: ComboboxComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::{push_event_sequenced, EventValue, InputKind, NativeEvent};
    use gpui::{
        AppContext, InteractiveElement, IntoElement, ParentElement, StatefulInteractiveElement,
        Styled,
    };

    use gpui_component::{
        combobox::{Combobox, ComboboxEvent, ComboboxState},
        IndexPath, Sizable,
    };

    let component_height = component_input_height(node.size.as_deref(), node.style.height);
    let options = native_select_options(&node.options);
    let mut accessibility = choice_accessibility(
        node.label.clone(),
        node.value.as_deref(),
        node.placeholder.clone(),
        &options,
    );

    if context.components.combobox_mut(&node.id).is_none() {
        let selected_indices = node
            .value
            .as_ref()
            .and_then(|value| {
                options
                    .iter()
                    .position(|option| option.value.as_ref() == value)
            })
            .map(IndexPath::new)
            .into_iter()
            .collect::<Vec<_>>();
        let search_event: SharedEvent = Arc::new(Mutex::new(node.search.clone()));
        let query: SharedQuery = Arc::new(Mutex::new(String::new()));
        let delegate = NativeComboboxDelegate::new(
            options.clone(),
            context.runtime.clone(),
            context.window_id,
            search_event.clone(),
            query.clone(),
        );
        let state = context.cx.new(|cx| {
            ComboboxState::new(delegate, selected_indices, context.window, cx).searchable(true)
        });
        let binding: SharedBinding<Option<String>> = Arc::new(Mutex::new(ControlledBinding::new(
            node.change.clone(),
            node.value.clone(),
        )));
        let runtime = context.runtime.clone();
        let window_id = context.window_id;
        let event_binding = binding.clone();
        let subscription = context.cx.subscribe_in(
            &state,
            context.window,
            move |_root, _state, event: &ComboboxEvent<NativeComboboxDelegate>, _window, _cx| {
                let ComboboxEvent::Change(values) = event else {
                    return;
                };
                let value = values.first().map(ToString::to_string);
                let event = event_binding
                    .lock()
                    .ok()
                    .and_then(|binding| binding.event.clone());

                if let Some(event) = event {
                    let event_value = value
                        .clone()
                        .map(EventValue::String)
                        .unwrap_or(EventValue::Nil);
                    let sequence = push_event_sequenced(
                        &runtime,
                        NativeEvent::Input {
                            kind: InputKind::Change,
                            window_id,
                            event,
                            value: Some(event_value),
                            masked: false,
                        },
                    );
                    if let (Ok(sequence), Ok(mut binding)) = (sequence, event_binding.lock()) {
                        binding.push_pending(value, sequence);
                    }
                }
            },
        );

        context.components.insert_combobox(
            &node.id,
            ComponentCombobox {
                state,
                binding,
                search_event,
                query,
                options: options.clone(),
                _subscription: subscription,
            },
        );
    }

    let combobox = context
        .components
        .combobox_mut(&node.id)
        .expect("component combobox should exist");
    if let Ok(mut search_event) = combobox.search_event.lock() {
        *search_event = node.search.clone();
    }

    let options_changed = combobox.options != options;
    if options_changed {
        combobox.options = options.clone();
        let delegate = NativeComboboxDelegate::new(
            options.clone(),
            context.runtime.clone(),
            context.window_id,
            combobox.search_event.clone(),
            combobox.query.clone(),
        );
        combobox.state.update(context.cx, |state, cx| {
            state.set_items(delegate, context.window, cx)
        });
    }

    let apply_value = combobox
        .binding
        .lock()
        .map(|mut binding| {
            binding.event = node.change.clone();
            binding.reconcile(&node.value, context.acknowledged_events)
        })
        .unwrap_or(true)
        || options_changed;
    let current_value = combobox
        .state
        .read(context.cx)
        .selected_value()
        .map(|value| value.to_string());
    if apply_value && current_value != node.value {
        let query = combobox
            .query
            .lock()
            .map(|query| query.clone())
            .unwrap_or_default();
        let filtered = filter_options(&options, &query);
        let selected_indices = node
            .value
            .as_ref()
            .and_then(|value| {
                filtered
                    .iter()
                    .position(|option| option.value.as_ref() == value)
            })
            .map(IndexPath::new)
            .into_iter()
            .collect::<Vec<_>>();
        combobox.state.update(context.cx, |state, cx| {
            state.set_selected_indices(selected_indices, context.window, cx)
        });
    }

    let current_accessibility_value = combobox
        .state
        .read(context.cx)
        .selected_value()
        .map(|value| value.to_string());
    accessibility.value =
        selected_choice_label(current_accessibility_value.as_deref(), &combobox.options);
    let mut element = Combobox::new(&combobox.state)
        .disabled(node.disabled || node.loading)
        .cleanable(node.cleanable)
        // The pinned upstream locale uses ComboBox, but its default lookup uses Combobox.
        .placeholder("Please select")
        .search_placeholder("Search...");
    if let Some(placeholder) = node.placeholder {
        element = element.placeholder(placeholder);
    }
    if let Some(search_placeholder) = node.search_placeholder {
        element = element.search_placeholder(search_placeholder);
    }
    element = match node.size.as_deref() {
        Some("xs") => element.xsmall(),
        Some("sm") => element.small(),
        Some("lg") => element.large(),
        _ => element,
    };

    let selector = node.id.clone();
    let mut accessible_element = gpui::div()
        .id(format!("combobox-accessibility-{}", node.id))
        .key_context(crate::element::ACTIVATABLE_CONTEXT)
        .debug_selector(move || selector)
        .role(gpui::Role::Group)
        .aria_label(accessibility.label)
        .w_full();
    if let Some(value) = accessibility.value {
        accessible_element = accessible_element.aria_value(value);
    }
    if let Some(placeholder) = accessibility.placeholder {
        accessible_element = accessible_element.aria_placeholder(placeholder);
    }
    let mut style = node.style;
    let accessible_element = forward_component_width(accessible_element, &mut style);

    accessible_element
        .child(constrain_full_size_component(
            apply_component_styles(element, style),
            component_height,
        ))
        .into_any_element()
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_combobox_component(
    node: ComboboxComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    let label = node
        .value
        .as_ref()
        .and_then(|value| node.options.iter().find(|option| &option.value == value))
        .map(|option| option.label.clone())
        .or(node.placeholder);

    render_component_fallback(node.style, label, Vec::new(), context)
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_select_component(
    node: SelectComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    let label = node
        .value
        .as_ref()
        .and_then(|value| node.options.iter().find(|option| &option.value == value))
        .map(|option| option.label.clone())
        .or(node.placeholder);

    render_component_fallback(node.style, label, Vec::new(), context)
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_input_component(
    element_id: usize,
    node: InputComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    super::super::render_input_primitive(
        element_id,
        element_id,
        InputNode {
            style: node.style,
            id: Some(node.id),
            value: node.value,
            placeholder: node.placeholder,
            focus_request: node.focus_request,
            change: node.change,
            keydown: None,
            keyup: None,
            focus: node.focus,
            blur: node.blur,
        },
        context,
    )
}

#[cfg(all(test, feature = "components"))]
mod tests {
    use super::{
        choice_accessibility, input_accessibility, native_select_options, ChoiceAccessibility,
        InputAccessibility,
    };
    use crate::{gpui, SelectOptionNode};

    #[gpui::test]
    fn a_controlled_update_while_composing_replaces_the_whole_edit(cx: &mut gpui::TestAppContext) {
        use gpui::EntityInputHandler;
        use gpui_component::input::InputState;

        cx.update(gpui_component::init);
        let (state, cx) = cx.add_window_view(InputState::new);
        cx.update(|window, cx| {
            state.update(cx, |state, cx| {
                state.set_value("ab", window, cx);
                state.set_selected_range(2..2, cx);
                // An input method composing "c" after "ab".
                state.replace_and_mark_text_in_range(None, "c", None, window, cx);
                assert_eq!(state.value().as_ref(), "abc");
                assert!(state.marked_text_range(window, cx).is_some());

                super::replace_input_value(state, "AB", window, cx);
                assert_eq!(state.value().as_ref(), "AB");
                assert_eq!(state.selected_range(), 2..2);
            })
        });
    }

    // `UI.input` and `text_surface` both edit through `InputState`.
    #[gpui::test]
    fn a_composition_selects_within_its_marked_text(cx: &mut gpui::TestAppContext) {
        use gpui::EntityInputHandler;
        use gpui_component::input::InputState;

        cx.update(gpui_component::init);
        let (state, cx) = cx.add_window_view(InputState::new);
        cx.update(|window, cx| {
            state.update(cx, |state, cx| {
                state.set_value("ab", window, cx);
                state.set_selected_range(2..2, cx);
                // The caret at the end of "に" (one UTF-16 unit, three bytes).
                state.replace_and_mark_text_in_range(None, "に", Some(1..1), window, cx);
                assert_eq!(state.selected_range(), 5..5);
                // Updated, "にほ" of "にほん" selected (as a clause being converted).
                state.replace_and_mark_text_in_range(None, "にほん", Some(0..2), window, cx);
                assert_eq!(state.value().as_ref(), "abにほん");
                assert_eq!(state.selected_range(), 2..8);
                // UTF-16 offsets past a surrogate pair.
                state.replace_and_mark_text_in_range(None, "😀か", Some(2..3), window, cx);
                assert_eq!(state.selected_range(), 6..9);
                assert_eq!(state.marked_text_range(window, cx), Some(2..5));
            })
        });
    }

    #[gpui::test]
    fn masked_input_ignores_copy_and_cut(cx: &mut gpui::TestAppContext) {
        use gpui::{ClipboardItem, Focusable, IntoElement, ParentElement, Render, Styled};
        use gpui_component::input::{Copy, Cut, Input, InputState};

        struct Host(gpui::Entity<InputState>);

        impl Render for Host {
            fn render(
                &mut self,
                _window: &mut gpui::Window,
                _cx: &mut gpui::Context<Self>,
            ) -> impl IntoElement {
                gpui::div().size_full().child(Input::new(&self.0))
            }
        }

        cx.update(gpui_component::init);
        let mut created = None;
        let (_root, cx) = cx.add_window_view(|window, cx| {
            let state = gpui::AppContext::new(cx, |cx| InputState::new(window, cx).masked(true));
            created = Some(state.clone());
            let host = gpui::AppContext::new(cx, |_cx| Host(state));
            gpui_component::Root::new(host, window, cx)
        });
        let state = created.expect("the window was built");

        cx.update(|window, cx| {
            cx.write_to_clipboard(ClipboardItem::new_string("keep-me".into()));
            state.update(cx, |state, cx| {
                state.set_value("hunter2", window, cx);
                state.set_selected_range(0..7, cx);
            });
            state.focus_handle(cx).focus(window, cx);
        });
        cx.run_until_parked();

        cx.dispatch_action(Copy);
        cx.dispatch_action(Cut);
        cx.run_until_parked();

        cx.update(|_window, cx| {
            assert_eq!(
                cx.read_from_clipboard().and_then(|item| item.text()),
                Some("keep-me".to_string())
            );
            assert_eq!(state.read(cx).value().as_ref(), "hunter2");
        });

        // Unmasking restores normal copy and cut.
        cx.update(|window, cx| {
            state.update(cx, |state, cx| {
                state.set_masked(false, window, cx);
                state.set_selected_range(0..7, cx);
            });
        });
        cx.run_until_parked();

        cx.dispatch_action(Copy);
        cx.run_until_parked();
        cx.update(|_window, cx| {
            assert_eq!(
                cx.read_from_clipboard().and_then(|item| item.text()),
                Some("hunter2".to_string())
            );
        });

        cx.dispatch_action(Cut);
        cx.run_until_parked();
        cx.update(|_window, cx| {
            assert_eq!(state.read(cx).value().as_ref(), "");
        });
    }

    #[test]
    fn input_accessibility_hides_masked_values() {
        assert_eq!(
            input_accessibility(
                "Display name".to_string(),
                "Ada".to_string(),
                Some("Name".to_string()),
                false,
                false,
            ),
            InputAccessibility {
                label: "Display name".to_string(),
                role: crate::gpui::Role::TextInput,
                value: Some("Ada".to_string()),
                placeholder: Some("Name".to_string()),
            }
        );

        assert_eq!(
            input_accessibility("Notes".to_string(), "a\nb".to_string(), None, false, true),
            InputAccessibility {
                label: "Notes".to_string(),
                role: crate::gpui::Role::MultilineTextInput,
                value: Some("a\nb".to_string()),
                placeholder: None,
            }
        );

        assert_eq!(
            input_accessibility(
                "Password".to_string(),
                "secret".to_string(),
                None,
                true,
                false
            ),
            InputAccessibility {
                label: "Password".to_string(),
                role: crate::gpui::Role::PasswordInput,
                value: None,
                placeholder: None,
            }
        );
    }

    #[test]
    fn input_a11y_text_runs_handle_multibyte_lines_and_selection() {
        use gpui_component::input::{build_text_runs, is_exposed_text_input_role, A11yTextRun};

        let empty = build_text_runs("", Some((0, 0)));
        assert_eq!(
            empty.runs,
            vec![A11yTextRun {
                value: String::new(),
                character_lengths: vec![],
            }]
        );
        assert_eq!(empty.selection, Some(((0, 0), (0, 0))));

        // Multi-byte UTF-8: h(1) é(2) l(1) l(1) o(1) ' '(1) 😀(4) = 11 bytes.
        let multibyte = "héllo 😀";
        let built = build_text_runs(multibyte, Some((3, multibyte.len())));
        assert_eq!(built.runs.len(), 1);
        assert_eq!(built.runs[0].value, multibyte);
        assert_eq!(built.runs[0].character_lengths, vec![1, 2, 1, 1, 1, 1, 4]);
        assert_eq!(built.selection, Some(((0, 2), (0, 7))));

        // Multi-line LF with trailing newline and reversed selection.
        let multiline = "a\né\n";
        let built = build_text_runs(multiline, Some((multiline.len(), 1)));
        assert_eq!(
            built.runs,
            vec![
                A11yTextRun {
                    value: "a\n".to_string(),
                    character_lengths: vec![1, 1],
                },
                A11yTextRun {
                    value: "é\n".to_string(),
                    character_lengths: vec![2, 1],
                },
                A11yTextRun {
                    value: String::new(),
                    character_lengths: vec![],
                },
            ]
        );
        assert_eq!(built.selection, Some(((2, 0), (0, 1))));

        // CRLF counts as a single 2-byte character; mid-CRLF clamps to that index.
        let crlf = "ab\r\nc";
        let built = build_text_runs(crlf, Some((2, 4)));
        assert_eq!(built.runs[0].character_lengths, vec![1, 1, 2]);
        assert_eq!(built.runs[1].character_lengths, vec![1]);
        assert_eq!(built.selection, Some(((0, 2), (1, 0))));
        assert_eq!(
            build_text_runs(crlf, Some((3, 3))).selection,
            Some(((0, 2), (0, 2)))
        );

        assert!(is_exposed_text_input_role(crate::gpui::Role::TextInput));
        assert!(is_exposed_text_input_role(
            crate::gpui::Role::MultilineTextInput
        ));
        assert!(!is_exposed_text_input_role(
            crate::gpui::Role::PasswordInput
        ));
        assert!(!is_exposed_text_input_role(
            crate::gpui::Role::GenericContainer
        ));
    }

    #[test]
    fn input_a11y_position_to_byte_offset_handles_multibyte_multiline_crlf_reversed_and_clamped() {
        use gpui::accesskit::{NodeId, TextPosition, TextSelection};
        use gpui_component::input::{
            build_text_runs, position_to_byte_offset, text_selection_to_byte_offsets,
        };

        // Empty text: any out-of-range position clamps to 0.
        assert_eq!(position_to_byte_offset("", 0, 0), 0);
        assert_eq!(position_to_byte_offset("", 0, 5), 0);
        assert_eq!(position_to_byte_offset("", 3, 2), 0);

        // Multi-byte UTF-8: h(1) é(2) l(1) l(1) o(1) ' '(1) 😀(4) = 11 bytes.
        let multibyte = "héllo 😀";
        assert_eq!(position_to_byte_offset(multibyte, 0, 0), 0);
        assert_eq!(position_to_byte_offset(multibyte, 0, 1), 1);
        assert_eq!(position_to_byte_offset(multibyte, 0, 2), 3);
        assert_eq!(position_to_byte_offset(multibyte, 0, 6), 7);
        assert_eq!(position_to_byte_offset(multibyte, 0, 7), 11);
        assert_eq!(position_to_byte_offset(multibyte, 0, 99), 11);

        // Round-trip every character boundary.
        let expected_offsets = [0, 1, 3, 4, 5, 6, 7, 11];
        for &offset in &expected_offsets {
            let built = build_text_runs(multibyte, Some((offset, offset)));
            let ((r, c), _) = built.selection.unwrap();
            assert_eq!(position_to_byte_offset(multibyte, r, c), offset);
        }

        // Multi-line LF with trailing newline.
        let multiline = "a\né\n";
        assert_eq!(position_to_byte_offset(multiline, 0, 0), 0);
        assert_eq!(position_to_byte_offset(multiline, 0, 1), 1);
        assert_eq!(position_to_byte_offset(multiline, 0, 2), 2);
        assert_eq!(position_to_byte_offset(multiline, 0, 50), 2);
        assert_eq!(position_to_byte_offset(multiline, 1, 0), 2);
        assert_eq!(position_to_byte_offset(multiline, 1, 1), 4);
        assert_eq!(position_to_byte_offset(multiline, 1, 2), 5);
        assert_eq!(position_to_byte_offset(multiline, 2, 0), 5);
        assert_eq!(position_to_byte_offset(multiline, 2, 10), 5);
        assert_eq!(position_to_byte_offset(multiline, 9, 0), 5);

        // CRLF counts as a single 2-byte character; never splits '\r' and '\n'.
        let crlf = "ab\r\nc";
        assert_eq!(position_to_byte_offset(crlf, 0, 0), 0);
        assert_eq!(position_to_byte_offset(crlf, 0, 1), 1);
        assert_eq!(position_to_byte_offset(crlf, 0, 2), 2);
        assert_eq!(position_to_byte_offset(crlf, 0, 3), 4);
        assert_eq!(position_to_byte_offset(crlf, 0, 99), 4);
        assert_eq!(position_to_byte_offset(crlf, 1, 0), 4);
        assert_eq!(position_to_byte_offset(crlf, 1, 1), 5);
        assert_eq!(position_to_byte_offset(crlf, 1, 9), 5);

        // Reversed selection and unknown node id handling.
        let ids = [NodeId(10), NodeId(20)];
        let reversed = TextSelection {
            anchor: TextPosition {
                node: NodeId(20),
                character_index: 1,
            },
            focus: TextPosition {
                node: NodeId(10),
                character_index: 1,
            },
        };
        assert_eq!(
            text_selection_to_byte_offsets(crlf, &ids, &reversed),
            Some((5, 1))
        );

        let clamped = TextSelection {
            anchor: TextPosition {
                node: NodeId(20),
                character_index: 99,
            },
            focus: TextPosition {
                node: NodeId(10),
                character_index: 99,
            },
        };
        assert_eq!(
            text_selection_to_byte_offsets(crlf, &ids, &clamped),
            Some((5, 4))
        );

        let unknown = TextSelection {
            anchor: TextPosition {
                node: NodeId(999),
                character_index: 0,
            },
            focus: TextPosition {
                node: NodeId(10),
                character_index: 0,
            },
        };
        assert_eq!(text_selection_to_byte_offsets(crlf, &ids, &unknown), None);
    }

    #[gpui::test]
    fn standalone_input_handles_a11y_set_selection_and_set_value(cx: &mut gpui::TestAppContext) {
        use gpui::{
            accesskit::{Action, ActionData, ActionRequest, Role, TextPosition, TextSelection},
            AppContext as _, Entity, Focusable as _, IntoElement, Render, Window,
        };
        use gpui_component::input::{Input, InputEvent, InputState};
        use std::cell::RefCell;
        use std::rc::Rc;

        struct StandaloneInputView {
            state: Entity<InputState>,
            disabled: bool,
        }

        impl Render for StandaloneInputView {
            fn render(
                &mut self,
                _window: &mut Window,
                _cx: &mut gpui::Context<Self>,
            ) -> impl IntoElement {
                Input::new(&self.state).disabled(self.disabled)
            }
        }

        cx.update(gpui_component::init);
        let changes = Rc::new(RefCell::new(Vec::<String>::new()));
        let (view, cx) = cx.add_window_view(|window, cx| {
            let state = cx.new(|cx| {
                let mut state = InputState::new(window, cx).multi_line(true);
                state.set_value("a\né\n", window, cx);
                state
            });
            let changes_cb = changes.clone();
            cx.subscribe(&state, move |_, state, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Change) {
                    changes_cb
                        .borrow_mut()
                        .push(state.read(cx).value().to_string());
                }
            })
            .detach();
            let inner = cx.new(|_| StandaloneInputView {
                state,
                disabled: false,
            });
            gpui_component::Root::new(inner, window, cx)
        });

        assert!(cx.simulate_a11y_activation());
        cx.run_until_parked();

        let inner = view.read_with(cx, |root, cx| {
            root.view()
                .clone()
                .downcast::<StandaloneInputView>()
                .unwrap()
                .read_with(cx, |v, _| v.state.clone())
        });
        let inner_view = view.read_with(cx, |root, _| {
            root.view()
                .clone()
                .downcast::<StandaloneInputView>()
                .unwrap()
        });
        let state = inner;
        cx.update(|window, cx| {
            window.focus(&state.focus_handle(cx), cx);
        });
        cx.run_until_parked();

        let update = cx.a11y_tree().expect("a11y tree update");
        let focused_node = update
            .nodes
            .iter()
            .find(|(id, _)| *id == update.focus)
            .map(|(_, node)| node)
            .expect("focused node in tree");
        assert_eq!(focused_node.role(), Role::MultilineTextInput);
        let run_ids = focused_node.children().to_vec();
        assert_eq!(run_ids.len(), 3);
        assert!(focused_node.supports_action(Action::SetTextSelection));
        assert!(focused_node.supports_action(Action::SetValue));

        // Reversed selection from end of line 2 (run 2 char 0 = byte 5) to '\n' on line 0 (run 0 char 1 = byte 1).
        assert!(cx.simulate_a11y_action(ActionRequest {
            action: Action::SetTextSelection,
            target_tree: update.tree_id,
            target_node: update.focus,
            data: Some(ActionData::SetTextSelection(TextSelection {
                anchor: TextPosition {
                    node: run_ids[2],
                    character_index: 0,
                },
                focus: TextPosition {
                    node: run_ids[0],
                    character_index: 1,
                },
            })),
        }));
        let (range, cursor, sel) = state.read_with(cx, |state, _| {
            (
                state.selected_range(),
                state.cursor(),
                state.a11y_text_runs().unwrap().selection,
            )
        });
        assert_eq!(range, 1..5);
        assert_eq!(cursor, 1);
        assert_eq!(sel, Some(((2, 0), (0, 1))));

        // Tree update reflects the updated reversed selection.
        let after_sel = cx.a11y_tree().expect("updated tree");
        let node = after_sel
            .nodes
            .iter()
            .find(|(id, _)| *id == update.focus)
            .map(|(_, node)| node)
            .unwrap();
        let tree_sel = node.text_selection().expect("text_selection on textbox");
        assert_eq!(tree_sel.anchor.node, run_ids[2]);
        assert_eq!(tree_sel.anchor.character_index, 0);
        assert_eq!(tree_sel.focus.node, run_ids[0]);
        assert_eq!(tree_sel.focus.character_index, 1);

        // Unknown run node id is ignored safely without changing selection.
        assert!(cx.simulate_a11y_action(ActionRequest {
            action: Action::SetTextSelection,
            target_tree: update.tree_id,
            target_node: update.focus,
            data: Some(ActionData::SetTextSelection(TextSelection {
                anchor: TextPosition {
                    node: gpui::accesskit::NodeId(999_999),
                    character_index: 0,
                },
                focus: TextPosition {
                    node: run_ids[0],
                    character_index: 0,
                },
            })),
        }));
        assert_eq!(state.read_with(cx, |s, _| s.selected_range()), 1..5);

        // SetValue updates the text and emits InputEvent::Change.
        assert!(cx.simulate_a11y_action(ActionRequest {
            action: Action::SetValue,
            target_tree: update.tree_id,
            target_node: update.focus,
            data: Some(ActionData::Value("updated".into())),
        }));
        assert_eq!(state.read_with(cx, |s, _| s.value().to_string()), "updated");
        assert_eq!(changes.borrow().as_slice(), &["updated".to_string()]);

        // Disabled input does not advertise or apply SetValue.
        inner_view.update(cx, |view, cx| {
            view.disabled = true;
            cx.notify();
        });
        cx.run_until_parked();
        let disabled_tree = cx.a11y_tree().expect("disabled tree");
        let disabled_node = disabled_tree
            .nodes
            .iter()
            .find(|(id, _)| *id == update.focus)
            .map(|(_, node)| node)
            .unwrap();
        assert!(!disabled_node.supports_action(Action::SetValue));
        assert!(cx.simulate_a11y_action(ActionRequest {
            action: Action::SetValue,
            target_tree: disabled_tree.tree_id,
            target_node: update.focus,
            data: Some(ActionData::Value("blocked".into())),
        }));
        assert_eq!(state.read_with(cx, |s, _| s.value().to_string()), "updated");
        assert_eq!(changes.borrow().as_slice(), &["updated".to_string()]);
    }

    #[gpui::test]
    fn wrapped_input_keeps_focus_on_outer_textbox_and_handles_a11y_actions(
        cx: &mut gpui::TestAppContext,
    ) {
        use gpui::{
            accesskit::{Action, ActionData, ActionRequest, Role, TextPosition, TextSelection},
            div, AppContext as _, Entity, Focusable as _, InteractiveElement as _, IntoElement,
            ParentElement as _, Render, StatefulInteractiveElement as _, Window,
        };
        use gpui_component::input::{Input, InputEvent, InputState};
        use std::cell::RefCell;
        use std::rc::Rc;

        struct WrappedInputView {
            state: Entity<InputState>,
        }

        impl Render for WrappedInputView {
            fn render(
                &mut self,
                window: &mut Window,
                cx: &mut gpui::Context<Self>,
            ) -> impl IntoElement {
                let focus_handle = self.state.focus_handle(cx);
                let mut wrapper = div()
                    .id("input-accessibility-field")
                    .role(Role::TextInput)
                    .aria_label("Display name")
                    .track_focus(&focus_handle.tab_stop(true));
                if window.is_a11y_active() {
                    if let Some(text_runs) = self.state.read(cx).a11y_text_runs() {
                        let run_ids = Rc::new(RefCell::new(Vec::new()));
                        let run_ids_for_children = run_ids.clone();
                        let state_for_selection = self.state.clone();
                        let state_for_value = self.state.clone();
                        wrapper = wrapper
                            .a11y_synthetic_children(move |builder| {
                                *run_ids_for_children.borrow_mut() = text_runs.write_to(builder);
                            })
                            .on_a11y_action(Action::SetTextSelection, move |data, _window, cx| {
                                if let Some(ActionData::SetTextSelection(selection)) = data {
                                    let run_ids = run_ids.borrow();
                                    state_for_selection.update(cx, |state, cx| {
                                        state.set_a11y_text_selection(selection, &run_ids, cx);
                                    });
                                }
                            })
                            .on_a11y_action(Action::SetValue, move |data, window, cx| {
                                if let Some(ActionData::Value(value)) = data {
                                    state_for_value.update(cx, |state, cx| {
                                        state.set_a11y_value(value.to_string(), window, cx);
                                    });
                                }
                            });
                    }
                }
                wrapper.child(Input::new(&self.state).role(Role::GenericContainer))
            }
        }

        cx.update(gpui_component::init);
        let changes = Rc::new(RefCell::new(Vec::<String>::new()));
        let (view, cx) = cx.add_window_view(|window, cx| {
            let state = cx.new(|cx| {
                let mut state = InputState::new(window, cx);
                state.set_value("héllo", window, cx);
                state
            });
            let changes_cb = changes.clone();
            cx.subscribe(&state, move |_, state, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Change) {
                    changes_cb
                        .borrow_mut()
                        .push(state.read(cx).value().to_string());
                }
            })
            .detach();
            let inner = cx.new(|_| WrappedInputView { state });
            gpui_component::Root::new(inner, window, cx)
        });

        assert!(cx.simulate_a11y_activation());
        cx.run_until_parked();

        let state = view.read_with(cx, |root, cx| {
            root.view()
                .clone()
                .downcast::<WrappedInputView>()
                .unwrap()
                .read_with(cx, |v, _| v.state.clone())
        });
        cx.update(|window, cx| {
            window.focus(&state.focus_handle(cx), cx);
        });
        cx.run_until_parked();

        // Focus MUST remain on the outer textbox node carrying the TextRun children,
        // NOT move to the inner GenericContainer Input.
        let update = cx.a11y_tree().expect("a11y tree update");
        let focused_node = update
            .nodes
            .iter()
            .find(|(id, _)| *id == update.focus)
            .map(|(_, node)| node)
            .expect("focused node in tree");
        assert_eq!(focused_node.role(), Role::TextInput);
        assert_eq!(focused_node.label(), Some("Display name"));
        let run_ids: Vec<_> = focused_node
            .children()
            .iter()
            .copied()
            .filter(|id| {
                update
                    .nodes
                    .iter()
                    .find(|(nid, _)| nid == id)
                    .is_some_and(|(_, n)| n.role() == Role::TextRun)
            })
            .collect();
        assert_eq!(run_ids.len(), 1);
        assert!(focused_node.text_selection().is_some());

        // Forward selection: char 1 ('é', byte 1) to char 4 ('l', byte 5).
        assert!(cx.simulate_a11y_action(ActionRequest {
            action: Action::SetTextSelection,
            target_tree: update.tree_id,
            target_node: update.focus,
            data: Some(ActionData::SetTextSelection(TextSelection {
                anchor: TextPosition {
                    node: run_ids[0],
                    character_index: 1,
                },
                focus: TextPosition {
                    node: run_ids[0],
                    character_index: 4,
                },
            })),
        }));
        assert_eq!(state.read_with(cx, |s, _| s.selected_range()), 1..5);
        assert_eq!(state.read_with(cx, |s, _| s.cursor()), 5);

        // SetValue propagates through InputEvent::Change.
        assert!(cx.simulate_a11y_action(ActionRequest {
            action: Action::SetValue,
            target_tree: update.tree_id,
            target_node: update.focus,
            data: Some(ActionData::Value("Grace".into())),
        }));
        assert_eq!(state.read_with(cx, |s, _| s.value().to_string()), "Grace");
        assert_eq!(changes.borrow().as_slice(), &["Grace".to_string()]);
    }

    #[test]
    fn choice_accessibility_uses_the_selected_visible_label() {
        let options = native_select_options(&[SelectOptionNode {
            label: "Elixir".to_string(),
            value: "ex".to_string(),
        }]);

        assert_eq!(
            choice_accessibility(
                "Language".to_string(),
                Some("ex"),
                Some("Choose a language".to_string()),
                &options,
            ),
            ChoiceAccessibility {
                label: "Language".to_string(),
                value: Some("Elixir".to_string()),
                placeholder: Some("Choose a language".to_string()),
            }
        );
    }
}

#[cfg(feature = "components")]
fn native_select_options(options: &[SelectOptionNode]) -> Vec<NativeSelectOption> {
    options
        .iter()
        .map(|option| NativeSelectOption {
            label: option.label.clone().into(),
            value: option.value.clone().into(),
            disabled: false,
            recorder: None,
        })
        .collect()
}

/// A select's options, each recording itself through `recorder` while its list is open.
#[cfg(feature = "components")]
fn native_choice_options(
    options: &[RadioOptionNode],
    recorder: &Arc<OptionRecorder>,
) -> Vec<NativeSelectOption> {
    options
        .iter()
        .enumerate()
        .map(|(row, option)| NativeSelectOption {
            label: option.label.clone().into(),
            value: option.value.clone().into(),
            disabled: option.disabled,
            recorder: Some((row, recorder.clone())),
        })
        .collect()
}
