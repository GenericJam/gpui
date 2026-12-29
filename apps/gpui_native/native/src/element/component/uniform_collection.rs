#![cfg(feature = "components")]

use crate::element::component_registry::ComponentRegistry;
use crate::{gpui, NativeTextInput};
use std::collections::{HashMap, HashSet};
use std::ops::Range;

/// The presses a collection sees, so that a click on an item is told from one on a control
/// in it, and a double-click is two clicks in a row on one item. The system counts clicks
/// by place: when the first makes the list move (a bar above it goes away), the second
/// lands on another item, which must not open.
#[derive(Clone, Default)]
pub(crate) struct ItemClicks(std::rc::Rc<std::cell::RefCell<Presses>>);

#[derive(Default)]
struct Presses {
    /// The item the first click of the current sequence landed on.
    first: Option<String>,
    /// Whether the last press was on a control in an item.
    on_control: bool,
}

impl ItemClicks {
    /// Notes a press anywhere in the window, the `count`th in a row at its place.
    fn pressed(&self, count: usize) {
        let mut presses = self.0.borrow_mut();
        presses.on_control = false;
        if count <= 1 {
            presses.first = None;
        }
    }

    /// Notes that the press just noted is on a control in an item.
    fn pressed_control(&self) {
        self.0.borrow_mut().on_control = true;
    }

    /// Notes a click on item `id`, the `count`th in a row there: whether it completes a
    /// double-click on the item, or `None` when it is a click on a control in it.
    pub(crate) fn click(&self, id: &str, count: usize) -> Option<bool> {
        let mut presses = self.0.borrow_mut();
        if presses.on_control {
            return None;
        }
        if count <= 1 {
            presses.first = Some(id.to_string());
        }
        Some(count == 2 && presses.first.as_deref() == Some(id))
    }

    /// An element of no size that notes every press in the window. A collection draws it
    /// before its items, so a press is noted before a control in an item claims it.
    pub(crate) fn observer(&self) -> impl gpui::IntoElement {
        use gpui::Styled;

        let clicks = self.clone();
        gpui::canvas(
            |_bounds, _window, _cx| (),
            move |_bounds, _prepaint, window, _cx| {
                window.on_mouse_event(move |event: &gpui::MouseDownEvent, phase, _window, _cx| {
                    if phase == gpui::DispatchPhase::Capture {
                        clicks.pressed(event.click_count);
                    }
                });
            },
        )
        .absolute()
        .size_0()
    }

    /// `control`, a control in an item, with the presses on it noted as its own. They still
    /// reach the elements around it: a popover opens by a press on the button in it.
    pub(crate) fn control(self, control: gpui::AnyElement) -> gpui::AnyElement {
        use gpui::IntoElement;

        ItemControl {
            control,
            clicks: self,
        }
        .into_any_element()
    }
}

/// See `ItemClicks::control`. It takes the control's own place in the layout.
struct ItemControl {
    control: gpui::AnyElement,
    clicks: ItemClicks,
}

impl gpui::IntoElement for ItemControl {
    type Element = Self;

    fn into_element(self) -> Self {
        self
    }
}

impl gpui::Element for ItemControl {
    type RequestLayoutState = ();
    type PrepaintState = gpui::Hitbox;

    fn id(&self) -> Option<gpui::ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static std::panic::Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _id: Option<&gpui::GlobalElementId>,
        _inspector_id: Option<&gpui::InspectorElementId>,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> (gpui::LayoutId, ()) {
        (self.control.request_layout(window, cx), ())
    }

    fn prepaint(
        &mut self,
        _id: Option<&gpui::GlobalElementId>,
        _inspector_id: Option<&gpui::InspectorElementId>,
        bounds: gpui::Bounds<gpui::Pixels>,
        _request_layout: &mut (),
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> gpui::Hitbox {
        let hitbox = window.insert_hitbox(bounds, gpui::HitboxBehavior::Normal);
        self.control.prepaint(window, cx);
        hitbox
    }

    fn paint(
        &mut self,
        _id: Option<&gpui::GlobalElementId>,
        _inspector_id: Option<&gpui::InspectorElementId>,
        _bounds: gpui::Bounds<gpui::Pixels>,
        _request_layout: &mut (),
        hitbox: &mut gpui::Hitbox,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) {
        let hitbox = hitbox.clone();
        let clicks = self.clicks.clone();
        window.on_mouse_event(move |_: &gpui::MouseDownEvent, phase, window, _cx| {
            if phase == gpui::DispatchPhase::Capture && hitbox.is_hovered(window) {
                clicks.pressed_control();
            }
        });
        self.control.paint(window, cx);
    }
}

pub(crate) struct ComponentUniformCollection {
    pub(crate) scroll_handle: gpui::UniformListScrollHandle,
    pub(crate) focus_handle: gpui::FocusHandle,
    pub(crate) clicks: ItemClicks,
    pub(crate) last_reveal: Option<(String, usize)>,
    pub(crate) last_requested_range: Option<Range<usize>>,
    pub(crate) pending_requested_range: Option<Range<usize>>,
    pub(crate) range_emit_scheduled: bool,
    pub(crate) input_entities: HashMap<String, gpui::Entity<NativeTextInput>>,
    pub(crate) tracked_input_ids: HashSet<String>,
    /// The inputs drawn in this frame so far.
    pub(crate) active_input_ids: HashSet<String>,
    pub(crate) components: ComponentRegistry,
}

impl ComponentUniformCollection {
    pub(crate) fn new(cx: &mut gpui::Context<'_, crate::ElixirRoot>) -> Self {
        Self {
            scroll_handle: gpui::UniformListScrollHandle::new(),
            focus_handle: cx.focus_handle(),
            clicks: ItemClicks::default(),
            last_reveal: None,
            last_requested_range: None,
            pending_requested_range: None,
            range_emit_scheduled: false,
            input_entities: HashMap::new(),
            tracked_input_ids: HashSet::new(),
            active_input_ids: HashSet::new(),
            components: ComponentRegistry::default(),
        }
    }

    /// Whether a text field in an item has the focus.
    pub(crate) fn editable_input_focused(&self, window: &gpui::Window, cx: &gpui::App) -> bool {
        crate::window::text_input_focused(&self.input_entities, window, cx)
            || self.components.editable_input_focused(window, cx)
    }

    /// Starts a frame. The uniform list draws items more than once in it: the first alone,
    /// to measure it, then the visible ones. What they hold (fields, open menus) stays when
    /// any of these draws has it, so it is pruned once they are done (`frame_end`).
    pub(crate) fn begin_frame(&mut self) {
        self.active_input_ids.clear();
        self.components.begin_render();
    }

    fn end_frame(
        &mut self,
        runtime: &crate::SharedRuntime,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) {
        let active_input_ids = std::mem::take(&mut self.active_input_ids);
        self.retain_inputs(&active_input_ids, runtime);
        self.components.finish_render(window, cx);
    }

    /// Retains only active input entities and removes the exact keys that left this
    /// collection from `runtime.input_values` (never by prefix, so sibling collections
    /// whose ids share a prefix keep their input values).
    pub(crate) fn retain_inputs(
        &mut self,
        active_input_ids: &HashSet<String>,
        runtime: &crate::SharedRuntime,
    ) {
        prune_input_values(
            &mut self.input_entities,
            &mut self.tracked_input_ids,
            active_input_ids,
            runtime,
        );
    }

    pub(crate) fn reconcile_reveal(
        &mut self,
        reveal: Option<(String, usize)>,
        strategy: Option<&str>,
    ) {
        if self.last_reveal == reveal {
            return;
        }
        self.last_reveal = reveal.clone();
        if let Some((_id, index)) = reveal {
            self.scroll_handle
                .scroll_to_item(index, scroll_strategy(strategy));
        }
    }

    /// Scrolls to the top the item the inspector asked for (`Inspector::request_reveal`):
    /// its position among the `loaded` items, the first of them at list index `offset`.
    pub(crate) fn reveal_requested(
        &self,
        runtime: &crate::SharedRuntime,
        window_id: u64,
        id: &str,
        offset: usize,
        loaded: usize,
    ) {
        if let Some(position) = runtime
            .inspector
            .take_reveal(window_id, id)
            .filter(|position| *position < loaded)
        {
            self.scroll_handle
                .scroll_to_item(offset.saturating_add(position), gpui::ScrollStrategy::Top);
        }
    }

    pub(crate) fn reset_range_without_event(&mut self, range_event: Option<&str>) {
        if range_event.is_none() {
            self.last_requested_range = None;
        }
    }
}

fn prune_input_values<T>(
    input_entities: &mut HashMap<String, T>,
    tracked_input_ids: &mut HashSet<String>,
    active_input_ids: &HashSet<String>,
    runtime: &crate::SharedRuntime,
) {
    let mut removed = Vec::new();
    input_entities.retain(|input_id, _entity| {
        let keep = active_input_ids.contains(input_id);
        if !keep {
            removed.push(input_id.clone());
        }
        keep
    });
    for input_id in tracked_input_ids.iter() {
        if !active_input_ids.contains(input_id) {
            removed.push(input_id.clone());
        }
    }
    *tracked_input_ids = active_input_ids.clone();
    if !removed.is_empty() {
        if let Ok(mut input_values) = runtime.input_values.lock() {
            for input_id in removed {
                input_values.remove(&input_id);
            }
        }
    }
}

pub(crate) fn controlled_index(
    total_count: usize,
    index: Option<u64>,
    value: Option<&str>,
    find_loaded: impl FnOnce(&str) -> Option<usize>,
) -> Option<usize> {
    index
        .and_then(|index| usize::try_from(index).ok())
        .filter(|index| *index < total_count)
        .or_else(|| value.and_then(find_loaded))
}

pub(crate) fn linear_key_target<T>(
    key: &str,
    items: &[T],
    selected: Option<usize>,
    total_count: usize,
    index: impl Fn(&T) -> usize,
    disabled: impl Fn(&T) -> bool,
) -> Option<usize> {
    match key {
        "down" => next_enabled(
            items,
            selected.map_or(0, |position| position.saturating_add(1)),
            &disabled,
        ),
        "up" => previous_enabled(items, selected.unwrap_or(items.len()), &disabled),
        "home" => items
            .iter()
            .position(|item| index(item) == 0 && !disabled(item)),
        "end" => items
            .iter()
            .rposition(|item| index(item).saturating_add(1) == total_count && !disabled(item)),
        "enter" | "space" => {
            selected.filter(|position| items.get(*position).is_some_and(|item| !disabled(item)))
        }
        _other => None,
    }
}

/// Whether a key press answers the element of `focus` (a collection's `phx-activate`, a
/// dialog's `phx-confirm`): a plain Enter, once per press however long it is held, while
/// the element itself has the focus and not a control in it.
pub(crate) fn activates(
    event: &gpui::KeyDownEvent,
    focus: &gpui::FocusHandle,
    window: &gpui::Window,
) -> bool {
    event.keystroke.key == "enter"
        && !event.keystroke.modifiers.modified()
        && !event.is_held
        && focus.is_focused(window)
}

pub(crate) fn next_enabled<T>(
    items: &[T],
    start: usize,
    disabled: impl Fn(&T) -> bool,
) -> Option<usize> {
    (start..items.len()).find(|position| !disabled(&items[*position]))
}

pub(crate) fn previous_enabled<T>(
    items: &[T],
    end: usize,
    disabled: impl Fn(&T) -> bool,
) -> Option<usize> {
    let end = end.min(items.len());
    (0..end).rev().find(|position| !disabled(&items[*position]))
}

pub(crate) fn controlled_reveal(
    total_count: usize,
    index: Option<u64>,
    value: Option<&str>,
    find_loaded: impl FnOnce(&str) -> Option<usize>,
) -> Option<(String, usize)> {
    index
        .and_then(|index| usize::try_from(index).ok())
        .filter(|index| *index < total_count)
        .map(|index| {
            (
                value
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("index-{index}")),
                index,
            )
        })
        .or_else(|| {
            value.and_then(|value| find_loaded(value).map(|index| (value.to_string(), index)))
        })
}

#[derive(Clone, Copy)]
pub(crate) enum CollectionKind {
    List,
    Tree,
    CodeViewer,
    DataTable,
}

impl CollectionKind {
    fn component<'a>(
        self,
        root: &'a mut crate::ElixirRoot,
        id: &str,
    ) -> Option<&'a mut ComponentUniformCollection> {
        match self {
            Self::List => root.components.virtual_list_mut(id),
            Self::Tree => root.components.tree_mut(id),
            Self::CodeViewer => root
                .components
                .code_viewer_mut(id)
                .map(|component| &mut component.collection),
            Self::DataTable => root
                .components
                .data_table_mut(id)
                .map(|component| &mut component.collection),
        }
    }
}

/// An element of no size that ends the collection's frame (`begin_frame`). The collection
/// draws it after its uniform list.
pub(crate) fn frame_end(
    kind: CollectionKind,
    id: String,
    cx: &gpui::Context<'_, crate::ElixirRoot>,
) -> impl gpui::IntoElement {
    use gpui::Styled;

    let root = cx.entity();
    gpui::canvas(
        move |_bounds, window, cx| {
            root.update(cx, |root, cx| {
                let runtime = root.runtime.clone();
                if let Some(component) = kind.component(root, &id) {
                    component.end_frame(&runtime, window, cx);
                }
            });
        },
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .size_0()
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn schedule_range(
    component: &mut ComponentUniformCollection,
    kind: CollectionKind,
    collection_id: &str,
    requested_range: Range<usize>,
    event: Option<&str>,
    runtime: &crate::SharedRuntime,
    window_id: u64,
    window: &gpui::Window,
    cx: &mut gpui::Context<'_, crate::ElixirRoot>,
) {
    let Some(event) = event else {
        return;
    };

    component.pending_requested_range = Some(requested_range);
    if component.range_emit_scheduled {
        return;
    }
    component.range_emit_scheduled = true;

    let collection_id = collection_id.to_string();
    let event = event.to_string();
    let runtime = runtime.clone();
    cx.defer_in(window, move |root, _window, _cx| {
        let Some(component) = kind.component(root, &collection_id) else {
            return;
        };
        component.range_emit_scheduled = false;
        let Some(requested_range) = component.pending_requested_range.take() else {
            return;
        };
        if component.last_requested_range.as_ref() == Some(&requested_range) {
            return;
        }
        component.last_requested_range = Some(requested_range.clone());
        emit_range(
            &runtime,
            window_id,
            &event,
            requested_range.start,
            requested_range.end,
        );
    });
}

pub(crate) fn emit_change(
    runtime: &crate::SharedRuntime,
    window_id: u64,
    event: Option<&str>,
    value: &str,
) {
    use crate::{push_event, EventValue, InputKind, NativeEvent};

    let Some(event) = event else {
        return;
    };
    let _ = push_event(
        runtime,
        NativeEvent::Input {
            kind: InputKind::Change,
            window_id,
            event: event.to_string(),
            value: Some(EventValue::String(value.to_string())),
            masked: false,
        },
    );
}

pub(crate) fn emit_cell_change(
    runtime: &crate::SharedRuntime,
    window_id: u64,
    event: Option<&str>,
    row_id: &str,
    column_id: &str,
) {
    use crate::{push_event, EventValue, InputKind, NativeEvent};

    let Some(event) = event else {
        return;
    };
    let _ = push_event(
        runtime,
        NativeEvent::Input {
            kind: InputKind::Change,
            window_id,
            event: event.to_string(),
            value: Some(EventValue::Strings(vec![
                row_id.to_string(),
                column_id.to_string(),
            ])),
            masked: false,
        },
    );
}

fn emit_range(
    runtime: &crate::SharedRuntime,
    window_id: u64,
    event: &str,
    first: usize,
    last: usize,
) {
    use crate::{push_event, NativeEvent};

    let _ = push_event(
        runtime,
        NativeEvent::VirtualRange {
            window_id,
            event: event.to_string(),
            first: first as u64,
            last: last as u64,
        },
    );
}

fn scroll_strategy(strategy: Option<&str>) -> gpui::ScrollStrategy {
    match strategy {
        Some("top") => gpui::ScrollStrategy::Top,
        Some("center") => gpui::ScrollStrategy::Center,
        Some("bottom") => gpui::ScrollStrategy::Bottom,
        _other => gpui::ScrollStrategy::Nearest,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Clone, Copy)]
    struct Item {
        index: usize,
        disabled: bool,
    }

    #[test]
    fn linear_navigation_skips_disabled_items_and_requires_loaded_endpoints() {
        let items = [
            Item {
                index: 40,
                disabled: false,
            },
            Item {
                index: 41,
                disabled: true,
            },
            Item {
                index: 42,
                disabled: false,
            },
        ];
        let target = |key, selected| {
            linear_key_target(
                key,
                &items,
                selected,
                100,
                |item| item.index,
                |item| item.disabled,
            )
        };

        assert_eq!(target("down", Some(0)), Some(2));
        assert_eq!(target("up", Some(2)), Some(0));
        assert_eq!(target("enter", Some(1)), None);
        assert_eq!(target("home", None), None);
        assert_eq!(target("end", None), None);
    }

    #[test]
    fn a_double_click_is_two_clicks_in_a_row_on_the_same_item() {
        let clicks = ItemClicks::default();
        let click = |id, count| {
            clicks.pressed(count);
            clicks.click(id, count)
        };
        assert_eq!(click("a", 1), Some(false));
        assert_eq!(click("a", 2), Some(true));
        assert_eq!(click("a", 3), Some(false));

        // The list moved under the pointer between the clicks.
        assert_eq!(click("a", 1), Some(false));
        assert_eq!(click("b", 2), Some(false));

        // An earlier click on the item, then a first click outside the list.
        assert_eq!(click("a", 1), Some(false));
        clicks.pressed(1);
        assert_eq!(click("a", 2), Some(false));
    }

    #[test]
    fn a_click_on_a_control_in_an_item_is_not_the_items() {
        let clicks = ItemClicks::default();
        for count in 1..=2 {
            clicks.pressed(count);
            clicks.pressed_control();
            assert_eq!(clicks.click("a", count), None);
        }

        // The control went away under the pointer after the first click.
        clicks.pressed(1);
        clicks.pressed_control();
        clicks.pressed(2);
        assert_eq!(clicks.click("a", 2), Some(false));
    }

    #[test]
    fn retain_inputs_prunes_only_exact_keys_not_shared_prefixes() {
        let runtime = std::sync::Arc::new(crate::runtime::RuntimeState::new());
        let items_key = "gpui-elixir-input-1-virtual-items-row1-id-title".to_string();
        let items_ui_key = "gpui-elixir-input-1-virtual-items-row1-ui-note".to_string();
        let items2_key = "gpui-elixir-input-1-virtual-items-2-row1-id-title".to_string();
        let items2_ui_key = "gpui-elixir-input-1-virtual-items-2-row1-ui-note".to_string();
        {
            let mut values = runtime.input_values.lock().unwrap();
            values.insert(items_key.clone(), "alpha".to_string());
            values.insert(items_ui_key.clone(), "alpha-ui".to_string());
            values.insert(items2_key.clone(), "beta".to_string());
            values.insert(items2_ui_key.clone(), "beta-ui".to_string());
        }

        let mut entities = HashMap::from([(items_key.clone(), ())]);
        let mut tracked = HashSet::from([items_key.clone(), items_ui_key.clone()]);
        prune_input_values(&mut entities, &mut tracked, &HashSet::new(), &runtime);

        assert!(entities.is_empty());
        assert!(tracked.is_empty());
        let values = runtime.input_values.lock().unwrap();
        assert!(!values.contains_key(&items_key));
        assert!(!values.contains_key(&items_ui_key));
        assert_eq!(values.get(&items2_key).map(String::as_str), Some("beta"));
        assert_eq!(
            values.get(&items2_ui_key).map(String::as_str),
            Some("beta-ui")
        );
    }
}

/// A screen reader's click on an item: a request to the item's own node, whatever is drawn
/// at its middle.
#[cfg(test)]
mod a11y_click_tests {
    use crate::gpui::{
        self,
        accesskit::{Action, ActionRequest, Role},
    };
    use crate::{
        event::NativeEvent, ButtonComponentNode, DataTableComponentNode, ElementNode, EventValue,
        StyleAttrs, TableColumnComponentNode, TableRowComponentNode, TreeComponentNode,
        TreeItemComponentNode, VirtualListComponentNode, VirtualListItemComponentNode,
    };

    /// A button over the item's whole width.
    fn button() -> ElementNode {
        ElementNode::ButtonComponent(ButtonComponentNode {
            style: StyleAttrs {
                width: Some(gpui::relative(1.)),
                ..StyleAttrs::default()
            },
            id: "more".to_string(),
            label: "More".to_string(),
            clipboard_text: None,
            file_prompt: None,
            file_max_bytes: 0,
            variant: None,
            size: None,
            disabled: false,
            selected: false,
            loading: false,
            outline: false,
            compact: false,
            children: Vec::new(),
            click: Some("pressed".to_string()),
            clipboard: None,
            clipboard_write: None,
            file_read: None,
        })
    }

    fn style() -> StyleAttrs {
        StyleAttrs {
            height: Some(gpui::px(200.).into()),
            ..StyleAttrs::default()
        }
    }

    fn list() -> ElementNode {
        ElementNode::VirtualListComponent(VirtualListComponentNode {
            style: style(),
            id: "rows".to_string(),
            label: None,
            selected: None,
            selected_index: None,
            reveal: None,
            reveal_index: None,
            reveal_strategy: None,
            total_count: 1,
            offset: 0,
            overscan: 0,
            item_height: 40.,
            disabled: false,
            scrollbar: None,
            children: vec![ElementNode::VirtualListItemComponent(
                VirtualListItemComponentNode {
                    style: StyleAttrs::default(),
                    id: "a".to_string(),
                    disabled: false,
                    children: vec![button()],
                },
            )],
            change: Some("selected".to_string()),
            activate: None,
            range: None,
        })
    }

    fn table() -> ElementNode {
        ElementNode::DataTableComponent(DataTableComponentNode {
            style: style(),
            id: "rows".to_string(),
            label: None,
            selected: None,
            selected_index: None,
            selected_column: None,
            reveal: None,
            reveal_index: None,
            reveal_strategy: None,
            sort_column: None,
            sort_direction: None,
            total_count: 1,
            offset: 0,
            overscan: 0,
            item_height: 40.,
            header_height: 40.,
            disabled: false,
            cell_padding: 12.0,
            sort_arrow: None,
            scrollbar: None,
            children: vec![
                ElementNode::TableColumnComponent(TableColumnComponentNode {
                    style: StyleAttrs::default(),
                    id: "name".to_string(),
                    label: "Name".to_string(),
                    width: 200.,
                    align: None,
                    sortable: false,
                }),
                ElementNode::TableRowComponent(TableRowComponentNode {
                    style: StyleAttrs::default(),
                    id: "a".to_string(),
                    disabled: false,
                    children: vec![button()],
                }),
            ],
            change: Some("selected".to_string()),
            activate: None,
            cell_change: None,
            sort: None,
            range: None,
        })
    }

    fn tree() -> ElementNode {
        ElementNode::TreeComponent(TreeComponentNode {
            style: style(),
            id: "rows".to_string(),
            label: None,
            selected: None,
            selected_index: None,
            reveal: None,
            reveal_index: None,
            reveal_strategy: None,
            total_count: 1,
            offset: 0,
            overscan: 0,
            item_height: 40.,
            disabled: false,
            children: vec![ElementNode::TreeItemComponent(TreeItemComponentNode {
                style: StyleAttrs::default(),
                id: "a".to_string(),
                parent_id: None,
                level: 1,
                branch: false,
                expanded: false,
                position: None,
                set_size: None,
                disabled: false,
                children: vec![button()],
            })],
            change: Some("selected".to_string()),
            activate: None,
            toggle: None,
            range: None,
        })
    }

    #[gpui::test]
    fn a_screen_readers_click_selects_an_item_that_holds_a_control(cx: &mut gpui::TestAppContext) {
        cx.update(gpui_component::init);
        for (tree, role) in [
            (list(), Role::ListBoxOption),
            (table(), Role::GridCell),
            (tree(), Role::TreeItem),
        ] {
            let runtime = std::sync::Arc::new(crate::runtime::RuntimeState::new());
            let state = std::sync::Arc::new(crate::WindowState::new(tree, Vec::new()));
            let view_runtime = runtime.clone();
            let (_view, cx) = cx.add_window_view(move |_window, _cx| {
                crate::ElixirRoot::new(state, view_runtime, 7, false, false, false)
            });
            assert!(cx.simulate_a11y_activation());
            cx.update(|window, _cx| window.refresh());
            cx.run_until_parked();

            let update = cx.a11y_tree().expect("the window's accessibility tree");
            let (item, _node) = update
                .nodes
                .iter()
                .find(|(_id, node)| node.role() == role)
                .expect("the item's node");
            assert!(cx.simulate_a11y_action(ActionRequest {
                action: Action::Click,
                target_tree: update.tree_id,
                target_node: *item,
                data: None,
            }));
            cx.run_until_parked();

            let events = runtime.take_events().expect("event queue");
            assert!(
                matches!(
                    events.as_slice(),
                    [NativeEvent::Input { event, value: Some(EventValue::String(id)), .. }]
                        if event == "selected" && id == "a"
                ),
                "{role:?}: {events:?}"
            );
        }
    }
}
