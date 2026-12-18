//! Radios in a group: elements with `accessibility_role="radio"`, an id and a click handler
//! inside an `accessibility_role="group"` element (a segmented control built from buttons)
//! are one radio group, as `UI.radio_group`'s options are: the group is one Tab stop, at
//! the checked radio (or the first enabled one), and the arrow keys click the next or
//! previous enabled radio, wrapping around (WAI-ARIA radio group). The app's
//! `accessibility_checked` stays authoritative: when it checks another radio while the
//! group has the focus, the focus follows the check; a click it turns down moves nothing.

use super::event::emit_click_event;
use super::ElementRenderContext;
use crate::{
    gpui, AccessibilityChecked, AccessibilityRole, ContainerNode, ElementNode, SharedRuntime,
};
use std::rc::Rc;

pub(crate) struct RadioGroup {
    ids: Vec<String>,
    clicks: Vec<String>,
    enabled: Vec<bool>,
    checked: Option<usize>,
    tab_stop: Option<usize>,
}

/// One radio of a group.
pub(crate) struct RadioMember {
    group: Rc<RadioGroup>,
    index: usize,
}

impl RadioGroup {
    /// The radios inside a group element's `children`, not counting those inside a group of
    /// their own or not displayed; `None` when it has none.
    pub(crate) fn of(children: &[ElementNode]) -> Option<Rc<Self>> {
        let mut group = RadioGroup {
            ids: Vec::new(),
            clicks: Vec::new(),
            enabled: Vec::new(),
            checked: None,
            tab_stop: None,
        };
        group.collect(children);
        if group.ids.is_empty() {
            return None;
        }
        group.tab_stop = group
            .checked
            .filter(|&index| group.enabled[index])
            .or_else(|| group.enabled.iter().position(|enabled| *enabled));
        Some(Rc::new(group))
    }

    fn collect(&mut self, children: &[ElementNode]) {
        for child in children {
            let ElementNode::Div(node) = child else {
                continue;
            };
            if node.style.display.as_deref() == Some("none") {
                continue;
            }
            match node.accessibility.role {
                Some(AccessibilityRole::Radio) => self.add(node),
                Some(AccessibilityRole::Group) => {}
                _ => self.collect(&node.children),
            }
        }
    }

    fn add(&mut self, node: &ContainerNode) {
        let (Some(id), Some(click)) = (&node.id, &node.click) else {
            return;
        };
        if self.checked.is_none()
            && matches!(node.accessibility.checked, Some(AccessibilityChecked::True))
        {
            self.checked = Some(self.ids.len());
        }
        self.ids.push(id.clone());
        self.clicks.push(click.clone());
        self.enabled.push(!node.accessibility.disabled);
    }

    pub(crate) fn member(self: &Rc<Self>, id: &str) -> Option<RadioMember> {
        let index = self.ids.iter().position(|member| member == id)?;
        Some(RadioMember {
            group: self.clone(),
            index,
        })
    }

    /// Moves the keyboard focus to the checked radio when the app checked another one
    /// since the group's last render while a radio of the group has the focus (an arrow key
    /// clicked it and the app took it). `key` names the group across renders.
    pub(crate) fn follow_check(&self, key: String, context: &mut ElementRenderContext<'_, '_>) {
        let checked = self.checked.map(|index| self.ids[index].clone());
        let last =
            context
                .window
                .use_keyed_state(format!("{key}-radio-checked"), context.cx, |_, _| {
                    checked.clone()
                });
        if last.read(context.cx) == &checked {
            return;
        }
        last.update(context.cx, |last, _| *last = checked.clone());
        let Some(checked) = checked else {
            return;
        };
        let handles = focus_handles(&context.runtime, context.window_id, &self.ids);
        let group_focused = handles
            .iter()
            .flatten()
            .any(|handle| handle.is_focused(context.window));
        let Some(checked) = self
            .ids
            .iter()
            .position(|id| id == &checked)
            .and_then(|index| handles[index].clone())
        else {
            return;
        };
        if group_focused && !checked.is_focused(context.window) {
            context
                .window
                .defer(context.cx, move |window, cx| checked.focus(window, cx));
        }
    }
}

impl RadioMember {
    /// Whether Tab stops at this radio: the group's one stop.
    pub(crate) fn tab_stop(&self) -> bool {
        self.group.tab_stop == Some(self.index)
    }

    /// The arrow keys on this radio focus the next or previous enabled radio and click it.
    pub(crate) fn arrow_keys(
        self,
        element: gpui::Div,
        runtime: SharedRuntime,
        window_id: u64,
    ) -> gpui::Div {
        use gpui::InteractiveElement;

        // The focus moves when the app checks the radio (`follow_check`).
        element.on_key_down(move |key, _window, cx| {
            let group = &self.group;
            let Some(target) = gpui_core::keyboard::radio_key_target(
                key.keystroke.key.as_str(),
                Some(self.index),
                &group.enabled,
            ) else {
                return;
            };
            emit_click_event(&runtime, window_id, &group.clicks[target]);
            cx.stop_propagation();
        })
    }
}

fn focus_handles(
    runtime: &SharedRuntime,
    window_id: u64,
    ids: &[String],
) -> Vec<Option<gpui::FocusHandle>> {
    let handles = runtime.focus_handles.lock().ok();
    ids.iter()
        .map(|id| {
            handles
                .as_ref()
                .and_then(|handles| handles.get(&(window_id, id.clone())).cloned())
        })
        .collect()
}
