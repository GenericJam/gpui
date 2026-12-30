use crate::element::ElementRenderContext;
use crate::{gpui, TreeComponentNode, TreeItemComponentNode};

#[cfg(not(feature = "components"))]
use super::render_component_fallback;
#[cfg(feature = "components")]
use crate::element::ElementNode;

#[cfg(feature = "components")]
use std::ops::Range;
#[cfg(feature = "components")]
use std::sync::Arc;

#[cfg(feature = "components")]
pub(crate) type ComponentTree = super::uniform_collection::ComponentUniformCollection;

#[cfg(feature = "components")]
#[derive(Clone, Debug)]
struct TreeItem {
    id: String,
    /// The item's tree position (`crate::element::child_positions`).
    index: usize,
    parent_id: Option<String>,
    level: usize,
    branch: bool,
    expanded: bool,
    position: Option<usize>,
    set_size: Option<usize>,
    disabled: bool,
    style: crate::StyleAttrs,
    children: Vec<ElementNode>,
}

#[cfg(feature = "components")]
#[derive(Clone)]
struct VisibleTree {
    id: String,
    items: Arc<Vec<TreeItem>>,
    offset: usize,
    total_count: usize,
    overscan: usize,
    selected: Option<String>,
    change_event: String,
    activate_event: Option<String>,
    toggle_event: String,
    range_event: Option<String>,
    item_height: f32,
    /// The layer and tree generation the tree was rendered in (`crate::inspect::in_layer`).
    layer: (u64, u64),
}

#[cfg(feature = "components")]
#[derive(Clone)]
struct TreeKey {
    id: String,
    parent_id: Option<String>,
    level: usize,
    branch: bool,
    expanded: bool,
    disabled: bool,
    index: usize,
}

#[cfg(feature = "components")]
pub(crate) fn render(
    element_id: usize,
    node: TreeComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::element::apply_generated_render_styles;
    use gpui::{
        uniform_list, InteractiveElement, IntoElement, ParentElement, Role,
        StatefulInteractiveElement, Styled,
    };

    // The items render when they come into view, numbered from where they stand.
    let positions = crate::element::child_positions(element_id, &node.children);
    let items = node
        .children
        .into_iter()
        .zip(positions)
        .filter_map(|(child, index)| match child {
            ElementNode::TreeItemComponent(item) => Some(TreeItem {
                id: item.id,
                index,
                parent_id: item.parent_id,
                level: usize::try_from(item.level).unwrap_or(usize::MAX).max(1),
                branch: item.branch,
                expanded: item.expanded,
                position: item.position.and_then(|value| usize::try_from(value).ok()),
                set_size: item.set_size.and_then(|value| usize::try_from(value).ok()),
                disabled: item.disabled,
                style: item.style,
                children: item.children,
            }),
            _other => None,
        })
        .collect::<Vec<_>>();
    let items = Arc::new(items);
    let total_count = usize::try_from(node.total_count).unwrap_or(usize::MAX);
    let offset = usize::try_from(node.offset)
        .unwrap_or(usize::MAX)
        .min(total_count);
    let overscan = usize::try_from(node.overscan).unwrap_or(usize::MAX);
    let keys = items
        .iter()
        .enumerate()
        .map(|(local_index, item)| TreeKey {
            id: item.id.clone(),
            parent_id: item.parent_id.clone(),
            level: item.level,
            branch: item.branch,
            expanded: item.expanded,
            disabled: item.disabled,
            index: offset.saturating_add(local_index),
        })
        .collect::<Vec<_>>();
    let selected_index = super::uniform_collection::controlled_index(
        total_count,
        node.selected_index,
        node.selected.as_deref(),
        |selected| {
            keys.iter()
                .find(|key| key.id == selected)
                .map(|key| key.index)
        },
    );

    if context.components.tree_mut(&node.id).is_none() {
        let component = ComponentTree::new(context.cx);
        context.components.insert_tree(&node.id, component);
    }

    let component = context
        .components
        .tree_mut(&node.id)
        .expect("tree component must exist after insertion");
    let reveal = super::uniform_collection::controlled_reveal(
        total_count,
        node.reveal_index,
        node.reveal.as_deref(),
        |reveal| {
            keys.iter()
                .find(|key| key.id == reveal)
                .map(|key| key.index)
        },
    );
    component.reconcile_reveal(reveal, node.reveal_strategy.as_deref());
    component.reveal_requested(
        &context.runtime,
        context.window_id,
        &node.id,
        offset,
        items.len(),
    );
    component.reset_range_without_event(node.range.as_deref());
    let scroll_handle = component.scroll_handle.clone();
    let focus_handle = component.focus_handle.clone();
    let clicks = component.clicks.clone();
    component.begin_frame();

    let visible_tree = VisibleTree {
        id: node.id.clone(),
        items: items.clone(),
        offset,
        total_count,
        overscan,
        selected: node.selected.clone(),
        change_event: node.change.clone().unwrap_or_default(),
        activate_event: node.activate.clone(),
        toggle_event: node.toggle.clone().unwrap_or_default(),
        range_event: node.range.clone(),
        item_height: context.points(node.item_height).max(1.0),
        layer: (
            crate::inspect::current_layer(),
            crate::inspect::current_generation(),
        ),
    };
    let processor = context.cx.processor(move |root, range, window, cx| {
        let (layer, generation) = visible_tree.layer;
        crate::inspect::in_layer(layer, generation, || {
            render_visible(root, &visible_tree, range, window, cx)
        })
    });
    let observer = crate::element::collection_observer(
        element_id,
        &node.id,
        "ui_tree",
        crate::inspect::InspectScroll::Handle {
            handle: scroll_handle.0.borrow().base_handle.clone(),
            scrollbar: crate::element::scroll::Scrollbar::Hidden,
        },
        Some(focus_handle.clone()),
        context,
    );

    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    let change_event = node.change.unwrap_or_default();
    let activate_event = node.activate;
    let toggle_event = node.toggle.unwrap_or_default();
    let key_items = keys.clone();
    let key_scroll = scroll_handle.clone();
    let key_focus = focus_handle.clone();
    let disabled = node.disabled;
    let selected_for_keys = selected_index
        .and_then(|selected_index| keys.iter().position(|key| key.index == selected_index));

    let container = apply_generated_render_styles(gpui::div(), node.style).id(node.id.clone());
    crate::element::register_test_target(
        container,
        node.id.clone(),
        Some(focus_handle.clone()),
        context,
    )
    .role(Role::Tree)
    .aria_label(node.label.unwrap_or_else(|| "Tree".to_string()))
    .child(clicks.observer())
    .children(observer)
    .track_focus(&focus_handle.tab_stop(!disabled))
    .on_key_down(move |event, window, cx| {
        // A control in an item keeps its keys.
        if disabled || !key_focus.is_focused(window) {
            return;
        }
        let Some(action) = key_action(
            event.keystroke.key.as_str(),
            &key_items,
            selected_for_keys,
            total_count,
        ) else {
            return;
        };
        match action {
            TreeAction::Select(position) => {
                let item = &key_items[position];
                super::uniform_collection::emit_change(
                    &runtime,
                    window_id,
                    Some(change_event.as_str()),
                    &item.id,
                );
                if super::uniform_collection::activates(event, &key_focus, window) {
                    super::uniform_collection::emit_change(
                        &runtime,
                        window_id,
                        activate_event.as_deref(),
                        &item.id,
                    );
                }
                key_scroll.scroll_to_item(item.index, gpui::ScrollStrategy::Nearest);
            }
            TreeAction::Toggle(position) => {
                super::uniform_collection::emit_change(
                    &runtime,
                    window_id,
                    Some(toggle_event.as_str()),
                    &key_items[position].id,
                );
            }
        }
        window.refresh();
        cx.stop_propagation();
    })
    .child(
        uniform_list(
            format!("gpui-elixir-tree-{window_id}-{}", node.id),
            total_count,
            processor,
        )
        .track_scroll(&scroll_handle)
        .size_full(),
    )
    .child(super::uniform_collection::frame_end(
        super::uniform_collection::CollectionKind::Tree,
        node.id,
        context.cx,
    ))
    .into_any_element()
}

#[cfg(feature = "components")]
fn render_visible(
    root: &mut crate::ElixirRoot,
    tree: &VisibleTree,
    range: Range<usize>,
    window: &mut gpui::Window,
    cx: &mut gpui::Context<'_, crate::ElixirRoot>,
) -> Vec<gpui::AnyElement> {
    use crate::element::apply_generated_render_styles;
    use gpui::{
        AccessibleAction, InteractiveElement, IntoElement, ParentElement, Role,
        StatefulInteractiveElement, Styled,
    };

    let runtime = root.runtime.clone();
    let window_id = root.window_id;
    let acknowledged_events = root.window_state.acknowledged_events();
    let tree_id = tree.id.as_str();
    let Some(component) = root.components.tree_mut(tree_id) else {
        return Vec::new();
    };
    let requested_range = range.start.saturating_sub(tree.overscan)
        ..range
            .end
            .saturating_add(tree.overscan)
            .min(tree.total_count);
    super::uniform_collection::schedule_range(
        component,
        super::uniform_collection::CollectionKind::Tree,
        &tree.id,
        requested_range,
        tree.range_event.as_deref(),
        &runtime,
        window_id,
        window,
        cx,
    );

    let mut active_input_ids = std::mem::take(&mut component.active_input_ids);
    let mut rendered = Vec::new();

    for index in range {
        let item = index
            .checked_sub(tree.offset)
            .and_then(|local_index| tree.items.get(local_index))
            .cloned();
        let Some(item) = item else {
            rendered.push(gpui::div().h(gpui::px(tree.item_height)).into_any_element());
            continue;
        };
        let item_id = item.id.clone();
        let selected = tree.selected.as_deref() == Some(item.id.as_str());
        let item_runtime = runtime.clone();
        let item_focus = component.focus_handle.clone();
        let item_clicks = component.clicks.clone();
        let select_event = tree.change_event.clone();
        let activate_event = tree.activate_event.clone();
        let toggle_event = tree.toggle_event.clone();
        let event_id = item.id.clone();
        let branch = item.branch;
        let item_element_id = format!("gpui-elixir-tree-item-{window_id}-{tree_id}-{item_id}");
        let observer = crate::element::item_observer(
            item.index,
            &item.id,
            "ui_tree_item",
            !item.disabled,
            &runtime,
            window_id,
        );
        // Named by the text inside it, as the inspector names it, while a screen reader is
        // connected; the text runs it says then get no nodes of their own.
        let name = window
            .is_a11y_active()
            .then(|| crate::element::content_text(&item.children))
            .filter(|name| !name.is_empty());
        let children = {
            let mut item_context = ElementRenderContext {
                runtime: runtime.clone(),
                window_id,
                acknowledged_events,
                next_element_id: 0,
                tree_index: item.index + 1,
                id_namespace: format!("tree-{tree_id}-{item_id}"),
                active_input_ids: &mut active_input_ids,
                input_entities: &mut component.input_entities,
                components: &mut component.components,
                window,
                cx,
                radio_group: None,
                scroll_reveal: None,
                said: name.clone(),
                item_clicks: Some(item_clicks.clone()),
            };
            item.children
                .into_iter()
                .map(|child| child.render(&mut item_context))
                .collect::<Vec<_>>()
        };
        let mut element = apply_generated_render_styles(gpui::div(), item.style)
            .h(gpui::px(tree.item_height))
            .id(item_element_id)
            .role(Role::TreeItem)
            .aria_level(item.level)
            .aria_selected(selected)
            .children(observer)
            .children(children);
        if let Some(name) = name {
            element = element.aria_label(name);
        }
        if let Some(position) = item.position {
            element = element.aria_position_in_set(position);
        }
        if let Some(set_size) = item.set_size {
            element = element.aria_size_of_set(set_size);
        }
        if item.branch {
            element = element.aria_expanded(item.expanded);
        }
        if selected {
            element = element.aria_active_descendant();
        }
        if !item.disabled {
            let select_runtime = item_runtime.clone();
            let select_id = event_id.clone();
            let select_focus = item_focus.clone();
            let select = std::rc::Rc::new(move |window: &mut gpui::Window, cx: &mut gpui::App| {
                select_focus.focus(window, cx);
                super::uniform_collection::emit_change(
                    &select_runtime,
                    window_id,
                    Some(select_event.as_str()),
                    &select_id,
                );
            });
            let a11y_select = select.clone();
            element = element
                .cursor(gpui::CursorStyle::PointingHand)
                .on_click(move |event, window, cx| {
                    let Some(double) = item_clicks.click(&event_id, event.click_count()) else {
                        return;
                    };
                    if branch && double {
                        item_focus.focus(window, cx);
                        super::uniform_collection::emit_change(
                            &item_runtime,
                            window_id,
                            Some(toggle_event.as_str()),
                            &event_id,
                        );
                    } else {
                        select(window, cx);
                        if double {
                            super::uniform_collection::emit_change(
                                &item_runtime,
                                window_id,
                                activate_event.as_deref(),
                                &event_id,
                            );
                        }
                    }
                })
                // Without it a screen reader's click is a press at the item's middle, which
                // a control there would take.
                .on_a11y_action(AccessibleAction::Click, move |_data, window, cx| {
                    a11y_select(window, cx);
                });
        }
        rendered.push(element.into_any_element());
    }

    component.active_input_ids = active_input_ids;
    rendered
}

#[cfg(feature = "components")]
#[derive(Clone, Copy)]
enum TreeAction {
    Select(usize),
    Toggle(usize),
}

#[cfg(feature = "components")]
fn key_action(
    key: &str,
    items: &[TreeKey],
    selected: Option<usize>,
    total_count: usize,
) -> Option<TreeAction> {
    match key {
        "left" => left_action(items, selected),
        "right" => right_action(items, selected),
        _other => super::uniform_collection::linear_key_target(
            key,
            items,
            selected,
            total_count,
            |item| item.index,
            |item| item.disabled,
        )
        .map(TreeAction::Select),
    }
}

#[cfg(feature = "components")]
fn left_action(items: &[TreeKey], selected: Option<usize>) -> Option<TreeAction> {
    let selected = selected?;
    let item = &items[selected];
    if item.disabled {
        return None;
    }
    if item.branch && item.expanded {
        return Some(TreeAction::Toggle(selected));
    }
    let parent = item.parent_id.as_ref()?;
    items
        .iter()
        .position(|candidate| candidate.id == *parent && !candidate.disabled)
        .map(TreeAction::Select)
}

#[cfg(feature = "components")]
fn right_action(items: &[TreeKey], selected: Option<usize>) -> Option<TreeAction> {
    let selected = selected?;
    let item = &items[selected];
    if item.disabled || !item.branch {
        return None;
    }
    if !item.expanded {
        return Some(TreeAction::Toggle(selected));
    }
    items
        .iter()
        .enumerate()
        .skip(selected + 1)
        .find(|(_position, candidate)| {
            candidate.level == item.level.saturating_add(1)
                && candidate.parent_id.as_deref() == Some(item.id.as_str())
                && !candidate.disabled
        })
        .map(|(position, _candidate)| TreeAction::Select(position))
}

#[cfg(not(feature = "components"))]
pub(crate) fn render(
    _element_id: usize,
    node: TreeComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    render_component_fallback(node.style, node.label, node.children, context)
}

#[cfg(feature = "components")]
pub(crate) fn render_item(
    node: TreeItemComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::element::apply_generated_render_styles;
    use gpui::{IntoElement, ParentElement};

    let children = node
        .children
        .into_iter()
        .map(|child| child.render(context))
        .collect::<Vec<_>>();
    apply_generated_render_styles(gpui::div(), node.style)
        .children(children)
        .into_any_element()
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_item(
    node: TreeItemComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    render_component_fallback(node.style, None, node.children, context)
}

#[cfg(all(test, feature = "components"))]
mod tests {
    use super::*;

    fn key(
        id: &str,
        parent_id: Option<&str>,
        level: usize,
        branch: bool,
        expanded: bool,
        disabled: bool,
        index: usize,
    ) -> TreeKey {
        TreeKey {
            id: id.to_string(),
            parent_id: parent_id.map(str::to_string),
            level,
            branch,
            expanded,
            disabled,
            index,
        }
    }

    #[test]
    fn tree_keys_expand_and_navigate_hierarchy_while_skipping_disabled_items() {
        let collapsed = vec![
            key("root", None, 1, true, false, false, 0),
            key("disabled", Some("root"), 2, false, false, true, 1),
            key("child", Some("root"), 2, false, false, false, 2),
        ];
        assert!(matches!(
            key_action("right", &collapsed, Some(0), collapsed.len()),
            Some(TreeAction::Toggle(0))
        ));
        assert!(matches!(
            key_action("down", &collapsed, Some(0), collapsed.len()),
            Some(TreeAction::Select(2))
        ));

        let mut expanded = collapsed;
        expanded[0].expanded = true;
        assert!(matches!(
            key_action("right", &expanded, Some(0), expanded.len()),
            Some(TreeAction::Select(2))
        ));
        assert!(matches!(
            key_action("left", &expanded, Some(2), expanded.len()),
            Some(TreeAction::Select(0))
        ));
        assert!(matches!(
            key_action("left", &expanded, Some(0), expanded.len()),
            Some(TreeAction::Toggle(0))
        ));
    }
}
