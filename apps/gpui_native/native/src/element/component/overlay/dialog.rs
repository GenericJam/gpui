#[cfg(feature = "components")]
use std::sync::{Arc, Mutex};

#[cfg(feature = "components")]
use super::request_open;
use super::{invalid_slots, render_slot};
use crate::{
    gpui, DialogComponentNode, DialogContentComponentNode, DialogTriggerComponentNode,
    ElementRenderContext,
};

#[cfg(feature = "components")]
pub(crate) fn render_dialog(
    tree_index: usize,
    node: DialogComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::element::component_registry::{
        ComponentDialog, ComponentOverlayState, DialogConfig,
    };
    use crate::element::controlled::ControlledBinding;
    use gpui::{
        AppContext, InteractiveElement, IntoElement, MouseButton, ParentElement, Role,
        StatefulInteractiveElement,
    };
    use gpui_component::WindowExt;

    // The content is a root of its own (in its own dialog layer), numbered from its
    // `:ui_dialog_content` node's absolute position in the window's tree.
    let trigger_at = super::slot_position(tree_index, &node.children, |child| {
        matches!(child, crate::ElementNode::DialogTriggerComponent(_))
    });
    let content_at = super::slot_position(tree_index, &node.children, |child| {
        matches!(child, crate::ElementNode::DialogContentComponent(_))
    });
    let (trigger, content) = match dialog_slots(node.children) {
        Some(slots) => slots,
        None => return invalid_slots(),
    };
    let content_tree = dialog_content_tree(content);
    let width = context.points(node.width.clamp(1.0, 4096.0));
    let dialog_layer = context
        .components
        .dialog_mut(&node.id)
        .and_then(|dialog| dialog.config.lock().ok().map(|config| config.dialog_layer))
        .unwrap_or_else(|| context.runtime.inspector.allocate_layer());
    let current_config = DialogConfig {
        title: node.title.clone(),
        width,
        overlay: node.overlay,
        closable: node.closable,
        keyboard: node.keyboard,
        close_button: node.close_button,
        centered: node.position.as_deref() == Some("center"),
        confirm: node.confirm.clone(),
        style: node.style.clone(),
        id: node.id.clone(),
        tree_index,
        dialog_layer,
    };

    if context.components.dialog_mut(&node.id).is_none() {
        let content_state = Arc::new(crate::WindowState::new(content_tree.clone(), Vec::new()));
        let binding = Arc::new(Mutex::new(ControlledBinding::new(
            node.change.clone(),
            node.open,
        )));
        let effective_open = Arc::new(Mutex::new(node.open));
        let opened = Arc::new(Mutex::new(false));
        let keyboard = Arc::new(Mutex::new(node.keyboard));
        let trigger_present = Arc::new(Mutex::new(trigger.is_some()));
        let trigger_focus = context.cx.focus_handle();
        let content_focus = context.cx.focus_handle();
        let close_focus = context.cx.focus_handle();
        let config = Arc::new(Mutex::new(current_config.clone()));
        let key_runtime = context.runtime.clone();
        let key_binding = binding.clone();
        let key_effective_open = effective_open.clone();
        let key_opened = opened.clone();
        let key_keyboard = keyboard.clone();
        let key_config = config.clone();
        let key_trigger_focus = trigger_focus.clone();
        let key_trigger_present = trigger_present.clone();
        let key_content_focus = content_focus.clone();
        let window_id = context.window_id;
        let key_handler = Arc::new(
            move |event: &gpui::KeyDownEvent, window: &mut gpui::Window, cx: &mut gpui::App| {
                let keyboard = key_keyboard.lock().map(|enabled| *enabled).unwrap_or(true);
                let closable = key_config
                    .lock()
                    .map(|config| config.closable)
                    .unwrap_or(true);
                if dialog_escape_enabled(keyboard, closable) && event.keystroke.key == "escape" {
                    if let Ok(mut state) = key_opened.lock() {
                        *state = false;
                    }
                    request_open(
                        &key_runtime,
                        window_id,
                        &key_binding,
                        &key_effective_open,
                        false,
                        true,
                    );
                    window.close_dialog(cx);
                    restore_dialog_trigger_focus(
                        window,
                        cx,
                        &key_trigger_focus,
                        &key_trigger_present,
                    );
                    cx.stop_propagation();
                } else if event.keystroke.key == "enter"
                    && event
                        .keystroke
                        .modifiers
                        .is_subset_of(&gpui::Modifiers::shift())
                {
                    // The dialog itself has the focus, as when it opened: no control in it
                    // is there to take Enter, so Enter answers the dialog.
                    if super::super::uniform_collection::activates(
                        event,
                        &key_content_focus,
                        window,
                    ) {
                        let confirm = key_config
                            .lock()
                            .ok()
                            .and_then(|config| config.confirm.clone());
                        if let Some(confirm) = confirm {
                            crate::element::event::emit_click_event(
                                &key_runtime,
                                window_id,
                                &confirm,
                            );
                        }
                    }
                    // A control in the dialog has seen the key by now. Left unhandled it
                    // would be typed, as a line break, into a focused field.
                    cx.stop_propagation();
                }
            },
        );
        let content_state_for_view = content_state.clone();
        let content_runtime = context.runtime.clone();
        let content_focus_for_view = content_focus.clone();
        let id_namespace = format!("dialog-{dialog_layer}");
        let content_view = context.cx.new(move |_cx| {
            crate::ElixirRoot::new_dialog(
                content_state_for_view,
                content_runtime,
                window_id,
                content_focus_for_view,
                key_handler,
                dialog_layer,
                id_namespace,
            )
        });
        context.components.insert_dialog(
            &node.id,
            ComponentDialog {
                overlay: ComponentOverlayState {
                    binding,
                    effective_open,
                    trigger_focus,
                    content_focus,
                },
                opened,
                keyboard,
                trigger_present,
                config,
                content: content_view,
                content_state,
                close_focus,
            },
        );
    }

    let dialog = context
        .components
        .dialog_mut(&node.id)
        .expect("component dialog should exist");
    dialog.content_state.set_tree(
        content_tree,
        context.acknowledged_events,
        crate::inspect::current_generation(),
        content_at,
    );
    if let Ok(mut keyboard) = dialog.keyboard.lock() {
        *keyboard = node.keyboard;
    }
    if let Ok(mut trigger_present) = dialog.trigger_present.lock() {
        *trigger_present = trigger.is_some();
    }
    if let Ok(mut config) = dialog.config.lock() {
        *config = current_config;
    }
    let force_open = dialog
        .overlay
        .binding
        .lock()
        .map(|mut binding| {
            binding.event = node.change.clone();
            binding.reconcile(&node.open, context.acknowledged_events)
        })
        .unwrap_or(true);
    if force_open {
        if let Ok(mut effective_open) = dialog.overlay.effective_open.lock() {
            *effective_open = node.open;
        }
    }
    let open = dialog
        .overlay
        .effective_open
        .lock()
        .map(|open| *open)
        .unwrap_or(node.open);
    let was_open = dialog.opened.lock().map(|opened| *opened).unwrap_or(false);

    let binding = dialog.overlay.binding.clone();
    let effective_open = dialog.overlay.effective_open.clone();
    let opened = dialog.opened.clone();
    let trigger_focus = dialog.overlay.trigger_focus.clone();
    let trigger_present = dialog.trigger_present.clone();
    let content_focus = dialog.overlay.content_focus.clone();
    let opened_focus = content_focus.clone();
    let close_focus = dialog.close_focus.clone();
    let content_view = dialog.content.clone();
    let content_state = dialog.content_state.clone();
    let config = dialog.config.clone();
    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    // Its close button, found and focused by `<id>-close` (`GPUI.Inspector`).
    if node.close_button {
        if let Ok(mut handles) = runtime.focus_handles.lock() {
            handles.insert((window_id, close_button_id(&node.id)), close_focus.clone());
        }
    }

    if open && !was_open {
        if let Ok(mut state) = opened.lock() {
            *state = true;
        }
        let callback_runtime = runtime.clone();
        let callback_binding = binding.clone();
        let callback_effective_open = effective_open.clone();
        let callback_opened = opened.clone();
        let callback_trigger_focus = trigger_focus.clone();
        let callback_trigger_present = trigger_present.clone();
        context.window.defer(context.cx, move |window, cx| {
            let content_view = content_view.clone();
            let content_state = content_state.clone();
            let callback_runtime = callback_runtime.clone();
            let callback_binding = callback_binding.clone();
            let callback_effective_open = callback_effective_open.clone();
            let callback_opened = callback_opened.clone();
            let config = config.clone();
            let observed_runtime = callback_runtime.clone();
            let panel_focus = content_focus.clone();
            window.open_dialog(cx, move |dialog, _window, _cx| {
                let config =
                    config
                        .lock()
                        .map(|config| config.clone())
                        .unwrap_or_else(|_poisoned| DialogConfig {
                            title: "Dialog".to_string(),
                            width: 448.0,
                            overlay: true,
                            closable: true,
                            keyboard: true,
                            close_button: true,
                            centered: false,
                            confirm: None,
                            style: crate::StyleAttrs::default(),
                            id: String::new(),
                            tree_index: 0,
                            dialog_layer,
                        });
                let (panel_observer, close_observer) = dialog_observers(
                    &observed_runtime,
                    window_id,
                    &config,
                    &content_state,
                    &panel_focus,
                    &close_focus,
                );
                let dialog = super::super::apply_component_styles(dialog, config.style)
                    .width(gpui::px(config.width))
                    .overlay(config.overlay)
                    .overlay_closable(config.closable)
                    .keyboard(config.keyboard && config.closable)
                    .close_button(config.close_button)
                    .centered(config.centered)
                    .close_button_identity(close_button_id(&config.id), close_focus.clone())
                    .observers(panel_observer, close_observer)
                    // A click on the title or the padding, or on a button that lets go of
                    // the keyboard, leaves the dialog itself focused, as when it opened.
                    .body_focus(panel_focus.clone())
                    // Enter belongs to the content: it goes on to the focused control (an
                    // input's submit, a button), or to `phx-confirm` when the dialog itself
                    // has the focus (`key_handler`). The app owns the open state and closes
                    // the dialog; Escape and the close button still dismiss it.
                    .on_ok(|_, _, cx| {
                        cx.propagate();
                        false
                    })
                    .on_close({
                        let runtime = callback_runtime.clone();
                        let binding = callback_binding.clone();
                        let effective_open = callback_effective_open.clone();
                        let opened = callback_opened.clone();
                        let trigger_focus = callback_trigger_focus.clone();
                        let trigger_present = callback_trigger_present.clone();
                        move |_event, window, cx| {
                            if let Ok(mut state) = opened.lock() {
                                *state = false;
                            }
                            request_open(
                                &runtime,
                                window_id,
                                &binding,
                                &effective_open,
                                false,
                                true,
                            );
                            restore_dialog_trigger_focus(
                                window,
                                cx,
                                &trigger_focus,
                                &trigger_present,
                            );
                        }
                    })
                    .child(content_view.clone());
                dialog.title(config.title)
            });
            window.defer(cx, move |window, cx| content_focus.focus(window, cx));
        });
    } else if !open && was_open {
        if let Ok(mut state) = opened.lock() {
            *state = false;
        }
        let restore_focus = trigger_focus.clone();
        let restore_present = trigger_present.clone();
        context.window.defer(context.cx, move |window, cx| {
            window.close_dialog(cx);
            restore_dialog_trigger_focus(window, cx, &restore_focus, &restore_present);
        });
    }

    let dialog_id = node.id.clone();
    let mut element = gpui::div().id(node.id);
    if let Some(trigger) = trigger {
        let trigger_runtime = runtime.clone();
        let trigger_binding = binding.clone();
        let trigger_effective_open = effective_open.clone();
        let key_runtime = runtime;
        let key_binding = binding;
        let key_effective_open = effective_open;
        let mouse_focus = trigger_focus.clone();
        let accessibility = super::overlay_trigger_accessibility(node.title.clone(), open);
        context.enter(trigger_at);
        let trigger_children = context.render_inside_control(&accessibility.label, |context| {
            render_dialog_trigger(trigger, context)
        });
        element = element.child(
            gpui::div()
                .id("trigger")
                .role(Role::Button)
                .aria_label(accessibility.label)
                .aria_expanded(accessibility.expanded)
                .track_focus(&trigger_focus.clone().tab_stop(true))
                .on_mouse_down(MouseButton::Left, move |_event, window, cx| {
                    mouse_focus.focus(window, cx);
                    request_open(
                        &trigger_runtime,
                        window_id,
                        &trigger_binding,
                        &trigger_effective_open,
                        true,
                        false,
                    );
                })
                .on_key_down(move |event, _window, cx| {
                    if !matches!(event.keystroke.key.as_str(), "enter" | "space") {
                        return;
                    }
                    request_open(
                        &key_runtime,
                        window_id,
                        &key_binding,
                        &key_effective_open,
                        true,
                        false,
                    );
                    cx.stop_propagation();
                })
                .child(trigger_children),
        );
    }

    let element = crate::element::register_test_target(
        element,
        dialog_id.clone(),
        Some(trigger_focus),
        context,
    );
    // Open, its id stands for the dialog (`GPUI.Inspector` focuses it there, as when it
    // opened) rather than its trigger in the page behind, which would let go of its focus
    // trap.
    if open {
        if let Ok(mut handles) = context.runtime.focus_handles.lock() {
            handles.insert((window_id, dialog_id), opened_focus);
        }
    }
    element.into_any_element()
}

/// The id of dialog `id`'s close button (×), which the dialog draws itself.
#[cfg(feature = "components")]
fn close_button_id(id: &str) -> String {
    format!("{id}-close")
}

/// What the inspector records of an open dialog, which gpui-component draws outside the
/// rendered tree: its panel, at the dialog's tree position (role `dialog`, named by its
/// title, focused while its content is, as when it opens), and its close button, a part of
/// it (`owner`) with its own id.
#[cfg(feature = "components")]
fn dialog_observers(
    runtime: &crate::SharedRuntime,
    window_id: u64,
    config: &crate::element::component_registry::DialogConfig,
    content_state: &crate::SharedWindow,
    content_focus: &gpui::FocusHandle,
    close_focus: &gpui::FocusHandle,
) -> (Option<gpui::AnyElement>, Option<gpui::AnyElement>) {
    use crate::inspect::{dialog_panel_observer, layer_observer, InspectMeta};

    if !runtime.inspector.enabled() {
        return (None, None);
    }
    let key = (window_id, config.dialog_layer);
    let panel = dialog_panel_observer(
        InspectMeta {
            id: Some(config.id.clone()),
            role: Some("dialog".to_string()),
            focus: Some(content_focus.clone()),
            ..InspectMeta::leaf(
                config.tree_index,
                "ui_dialog",
                Some(config.title.clone()),
                None,
            )
        },
        runtime.clone(),
        window_id,
        config.dialog_layer,
        content_state.clone(),
    );
    let close = config.close_button.then(|| {
        layer_observer(
            InspectMeta {
                id: Some(close_button_id(&config.id)),
                owner: Some(config.tree_index as u32),
                features: vec!["click".to_string(), "focus".to_string()],
                role: Some("button".to_string()),
                focus: Some(close_focus.clone()),
                ..InspectMeta::leaf(0, "dialog_close", Some("Close".to_string()), None)
            },
            runtime.clone(),
            key,
        )
    });
    (Some(panel), close)
}

#[cfg(feature = "components")]
fn dialog_escape_enabled(keyboard: bool, closable: bool) -> bool {
    keyboard && closable
}

#[cfg(feature = "components")]
fn restore_dialog_trigger_focus(
    window: &mut gpui::Window,
    cx: &mut gpui::App,
    trigger_focus: &gpui::FocusHandle,
    trigger_present: &Arc<Mutex<bool>>,
) {
    if trigger_present
        .lock()
        .map(|present| *present)
        .unwrap_or(false)
    {
        trigger_focus.focus(window, cx);
    }
}

#[cfg(all(test, feature = "components"))]
mod tests {
    use super::dialog_escape_enabled;
    use crate::gpui;

    #[test]
    fn escape_requires_both_keyboard_and_closable_policy() {
        assert!(dialog_escape_enabled(true, true));
        assert!(!dialog_escape_enabled(false, true));
        assert!(!dialog_escape_enabled(true, false));
        assert!(!dialog_escape_enabled(false, false));
    }

    /// A window with an open dialog that has no trigger, holding a `<button>`.
    fn tree(open: bool) -> crate::ElementNode {
        let mut button = crate::ContainerNode::plain_div(crate::StyleAttrs::default(), Vec::new());
        button.id = Some("cancel".to_string());
        button.accessibility.role = Some(crate::AccessibilityRole::Button);
        button.click = Some("cancel".to_string());
        button.style.width = Some(gpui::px(80.).into());
        button.style.height = Some(gpui::px(24.).into());
        crate::ElementNode::DialogComponent(crate::DialogComponentNode {
            style: crate::StyleAttrs::default(),
            id: "question".to_string(),
            open,
            title: "Question".to_string(),
            width: 320.,
            overlay: true,
            closable: true,
            keyboard: true,
            close_button: true,
            position: None,
            children: vec![crate::ElementNode::DialogContentComponent(
                crate::DialogContentComponentNode {
                    style: crate::StyleAttrs::default(),
                    children: vec![crate::ElementNode::Div(button)],
                },
            )],
            change: None,
            confirm: None,
        })
    }

    /// The view answers the click before the next frame, so one frame both sees that
    /// nothing has the focus and closes the dialog.
    #[gpui::test]
    fn a_click_that_closes_the_dialog_leaves_no_focus_in_it(cx: &mut gpui::TestAppContext) {
        use gpui::AppContext as _;

        cx.update(gpui_component::init);
        let runtime = std::sync::Arc::new(crate::runtime::RuntimeState::new());
        let state = std::sync::Arc::new(crate::WindowState::new(tree(true), Vec::new()));
        let (view_state, view_runtime) = (state.clone(), runtime.clone());
        let (_root, cx) = cx.add_window_view(move |window, cx| {
            let view = cx.new(|_cx| {
                crate::ElixirRoot::new(view_state, view_runtime, 1, false, false, false)
            });
            gpui_component::Root::new(view, window, cx)
        });
        cx.run_until_parked();
        let position = cx.debug_bounds("cancel").expect("the button").center();
        cx.update(|window, cx| assert!(window.focused(cx).is_some()));

        cx.update(|window, cx| {
            let button = gpui::MouseButton::Left;
            let modifiers = gpui::Modifiers::default();
            window.dispatch_event(
                gpui::PlatformInput::MouseMove(gpui::MouseMoveEvent {
                    position,
                    pressed_button: None,
                    modifiers,
                }),
                cx,
            );
            window.dispatch_event(
                gpui::PlatformInput::MouseDown(gpui::MouseDownEvent {
                    button,
                    position,
                    modifiers,
                    click_count: 1,
                    first_mouse: false,
                }),
                cx,
            );
            window.dispatch_event(
                gpui::PlatformInput::MouseUp(gpui::MouseUpEvent {
                    button,
                    position,
                    modifiers,
                    click_count: 1,
                }),
                cx,
            );
            assert!(
                window.focused(cx).is_none(),
                "the click lets go of the focus"
            );
            state.replace_tree(tree(false), 0);
            window.refresh();
        });
        cx.run_until_parked();

        assert_eq!(runtime.take_events().expect("event queue").len(), 1);
        cx.update(|window, cx| assert!(window.focused(cx).is_none()));
    }
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_dialog(
    _element_id: usize,
    node: DialogComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    let (trigger, content) = match dialog_slots(node.children) {
        Some(slots) => slots,
        None => return invalid_slots(),
    };
    use gpui::{IntoElement, ParentElement};
    let mut element = crate::apply_generated_render_styles(gpui::div(), node.style);
    if let Some(trigger) = trigger {
        element = element.child(render_dialog_trigger(trigger, context));
    }
    element
        .child(render_dialog_content(content, context))
        .into_any_element()
}

fn dialog_slots(
    children: Vec<crate::ElementNode>,
) -> Option<(
    Option<DialogTriggerComponentNode>,
    DialogContentComponentNode,
)> {
    let mut trigger = None;
    let mut content = None;
    for child in children {
        match child {
            crate::ElementNode::DialogTriggerComponent(node) if trigger.is_none() => {
                trigger = Some(node);
            }
            crate::ElementNode::DialogContentComponent(node) if content.is_none() => {
                content = Some(node);
            }
            _other => return None,
        }
    }
    Some((trigger, content?))
}

#[cfg(feature = "components")]
fn dialog_content_tree(content: DialogContentComponentNode) -> crate::ElementNode {
    crate::ElementNode::Div(crate::ContainerNode::plain_div(
        content.style,
        content.children,
    ))
}

pub(crate) fn render_dialog_trigger(
    node: DialogTriggerComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    render_slot(node.style, node.children, context)
}

pub(crate) fn render_dialog_content(
    node: DialogContentComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    render_slot(node.style, node.children, context)
}
