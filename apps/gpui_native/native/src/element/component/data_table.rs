use crate::element::ElementRenderContext;
use crate::{gpui, DataTableComponentNode, TableColumnComponentNode, TableRowComponentNode};

#[cfg(not(feature = "components"))]
use super::render_component_fallback;
#[cfg(feature = "components")]
use crate::element::ElementNode;

#[cfg(feature = "components")]
use std::ops::Range;
#[cfg(feature = "components")]
use std::sync::Arc;

#[cfg(feature = "components")]
pub(crate) struct ComponentDataTable {
    pub(crate) collection: super::uniform_collection::ComponentUniformCollection,
    horizontal_scroll_handle: gpui::ScrollHandle,
}

#[cfg(feature = "components")]
impl ComponentDataTable {
    pub(crate) fn new(cx: &mut gpui::Context<'_, crate::ElixirRoot>) -> Self {
        Self {
            collection: super::uniform_collection::ComponentUniformCollection::new(cx),
            horizontal_scroll_handle: gpui::ScrollHandle::new(),
        }
    }
}

#[cfg(feature = "components")]
#[derive(Clone, Debug)]
struct TableColumn {
    id: String,
    label: String,
    width: f32,
    align: String,
    sortable: bool,
    style: crate::StyleAttrs,
}

#[cfg(feature = "components")]
#[derive(Clone, Debug)]
struct TableRow {
    id: String,
    /// The row's tree position, and its cells' (`crate::element::child_positions`).
    index: usize,
    cell_indexes: Vec<usize>,
    disabled: bool,
    style: crate::StyleAttrs,
    cells: Vec<ElementNode>,
}

#[cfg(feature = "components")]
#[derive(Clone)]
struct VisibleTable {
    id: String,
    columns: Arc<Vec<TableColumn>>,
    rows: Arc<Vec<TableRow>>,
    offset: usize,
    total_count: usize,
    overscan: usize,
    selected: Option<String>,
    change_event: Option<String>,
    activate_event: Option<String>,
    cell_change_event: Option<String>,
    range_event: Option<String>,
    item_height: f32,
    content_width: f32,
    selected_background: gpui::Hsla,
    selected_foreground: gpui::Hsla,
    border: gpui::Hsla,
    selected_border: Option<gpui::Hsla>,
    cell_padding: f32,
    /// The layer and tree generation the table was rendered in (`crate::inspect::in_layer`).
    layer: (u64, u64),
}

#[cfg(feature = "components")]
#[derive(Clone)]
struct TableKey {
    id: String,
    disabled: bool,
    index: usize,
}

#[cfg(feature = "components")]
pub(crate) fn render(
    element_id: usize,
    node: DataTableComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use crate::element::apply_generated_render_styles;
    use gpui::{
        uniform_list, InteractiveElement, IntoElement, ParentElement, Role,
        StatefulInteractiveElement, Styled,
    };
    use gpui_component::{
        scroll::{ScrollableElement, ScrollableMask},
        ActiveTheme,
    };

    // The rows render when they come into view, numbered from where they stand.
    let positions = crate::element::child_positions(element_id, &node.children);
    let mut columns = Vec::new();
    let mut rows = Vec::new();
    for (child, index) in node.children.into_iter().zip(positions) {
        match child {
            ElementNode::TableColumnComponent(column) => columns.push(TableColumn {
                id: column.id,
                label: column.label,
                width: context.points(column.width),
                align: column.align.unwrap_or_else(|| "left".to_string()),
                sortable: column.sortable,
                style: column.style,
            }),
            ElementNode::TableRowComponent(row) => rows.push(TableRow {
                id: row.id,
                index,
                cell_indexes: crate::element::child_positions(index, &row.children),
                disabled: row.disabled,
                style: row.style,
                cells: row.children,
            }),
            _other => {}
        }
    }

    let total_count = usize::try_from(node.total_count).unwrap_or(usize::MAX);
    let offset = usize::try_from(node.offset)
        .unwrap_or(usize::MAX)
        .min(total_count);
    let overscan = usize::try_from(node.overscan).unwrap_or(usize::MAX);
    let keys = rows
        .iter()
        .enumerate()
        .map(|(local_index, row)| TableKey {
            id: row.id.clone(),
            disabled: row.disabled,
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

    if context.components.data_table_mut(&node.id).is_none() {
        let component = ComponentDataTable::new(context.cx);
        context.components.insert_data_table(&node.id, component);
    }
    let component = context
        .components
        .data_table_mut(&node.id)
        .expect("data table component must exist after insertion");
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
    component
        .collection
        .reconcile_reveal(reveal, node.reveal_strategy.as_deref());
    component.collection.reveal_requested(
        &context.runtime,
        context.window_id,
        &node.id,
        offset,
        rows.len(),
    );
    component
        .collection
        .reset_range_without_event(node.range.as_deref());

    let vertical_scroll = component.collection.scroll_handle.clone();
    let horizontal_scroll = component.horizontal_scroll_handle.clone();
    let focus_handle = component.collection.focus_handle.clone();
    let clicks = component.collection.clicks.clone();
    component.collection.begin_frame();
    let content_width = columns.iter().map(|column| column.width).sum::<f32>();
    let columns = Arc::new(columns);
    let rows = Arc::new(rows);
    let theme = context.cx.theme();
    let colors = crate::theme_colors::AppColors::of(context.cx);
    let border = colors.table_row_border.unwrap_or(theme.border);
    let cell_padding = context.points(node.cell_padding).max(0.0);
    let (selected_background, selected_foreground) = colors.selected_row();
    let visible = VisibleTable {
        id: node.id.clone(),
        columns: columns.clone(),
        rows: rows.clone(),
        offset,
        total_count,
        overscan,
        selected: node.selected.clone(),
        change_event: node.change.clone(),
        activate_event: node.activate.clone(),
        cell_change_event: node.cell_change.clone(),
        range_event: node.range.clone(),
        item_height: context.points(node.item_height).max(1.0),
        content_width,
        selected_background,
        selected_foreground,
        border,
        selected_border: colors.table_selected_border,
        cell_padding,
        layer: (
            crate::inspect::current_layer(),
            crate::inspect::current_generation(),
        ),
    };
    let processor = context.cx.processor(move |root, range, window, cx| {
        let (layer, generation) = visible.layer;
        crate::inspect::in_layer(layer, generation, || {
            render_visible_rows(root, &visible, range, window, cx)
        })
    });
    let always_scrollbar = node.scrollbar.as_deref() == Some("always");
    let observer = crate::element::collection_observer(
        element_id,
        &node.id,
        "ui_data_table",
        crate::inspect::InspectScroll::Grid {
            rows: vertical_scroll.0.borrow().base_handle.clone(),
            columns: horizontal_scroll.clone(),
            scrollbar: if always_scrollbar {
                crate::element::scroll::Scrollbar::Over
            } else {
                crate::element::scroll::Scrollbar::Hidden
            },
        },
        Some(focus_handle.clone()),
        context,
    );

    let header = render_header(
        &columns,
        &Header {
            sort_column: node.sort_column.as_deref(),
            sort_direction: node.sort_direction.as_deref(),
            sort_event: node.sort.as_deref(),
            icon: node.sort_arrow.as_deref() == Some("icon"),
            height: context.points(node.header_height),
            cell_padding,
            arrow_scale: context.runtime.ui_scale(),
            background: colors.table_head.unwrap_or(theme.secondary),
            foreground: colors
                .table_head_foreground
                .unwrap_or(theme.secondary_foreground),
            border: colors.table_head_border.unwrap_or(border),
        },
        &context.runtime,
        context.window_id,
    );
    let table_id = node.id.clone();
    let content = gpui::div()
        .w(gpui::px(content_width))
        .min_w_full()
        .h_full()
        .flex()
        .flex_col()
        .child(header)
        .child(
            uniform_list(
                format!(
                    "gpui-elixir-data-table-list-{}-{table_id}",
                    context.window_id
                ),
                total_count,
                processor,
            )
            .track_scroll(&vertical_scroll)
            .flex_1()
            .min_h_0(),
        );
    let viewport = gpui::div()
        .id(format!(
            "gpui-elixir-data-table-horizontal-{}-{table_id}",
            context.window_id
        ))
        .size_full()
        .relative()
        .overflow_hidden()
        .track_scroll(&horizontal_scroll)
        .child(content)
        .child(ScrollableMask::new(
            gpui::Axis::Horizontal,
            &horizontal_scroll,
        ))
        .horizontal_scrollbar(&horizontal_scroll);

    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    let change_event = node.change.clone();
    let activate_event = node.activate.clone();
    let cell_change_event = node.cell_change.clone();
    let key_rows = keys.clone();
    let key_columns = columns.clone();
    let key_scroll = vertical_scroll.clone();
    let key_focus = focus_handle.clone();
    let selected_position =
        selected_index.and_then(|index| keys.iter().position(|key| key.index == index));
    let selected_column = node
        .selected_column
        .as_deref()
        .and_then(|id| columns.iter().position(|column| column.id == id))
        .unwrap_or(0)
        .min(columns.len().saturating_sub(1));
    let disabled = node.disabled;

    // What the scrollbar covers.
    let covered = always_scrollbar.then(crate::element::scroll::Content::default);
    let scrollbar = covered.clone().map(|content| {
        crate::element::scroll::collection_scrollbar(
            &table_id,
            vertical_scroll.0.borrow().base_handle.clone(),
            Some(horizontal_scroll.clone()),
            content,
            context,
        )
    });
    let container = apply_generated_render_styles(gpui::div(), node.style).id(table_id.clone());
    crate::element::register_test_target(container, table_id, Some(focus_handle.clone()), context)
        .role(Role::Grid)
        .aria_label(node.label.unwrap_or_else(|| "Data table".to_string()))
        .aria_row_count(total_count.saturating_add(1))
        .aria_column_count(columns.len())
        .child(clicks.observer())
        .children(observer)
        .track_focus(&focus_handle.tab_stop(!disabled))
        .on_key_down(move |event, window, cx| {
            // A control in a row keeps its keys.
            if disabled
                || !key_focus.is_focused(window)
                || key_rows.is_empty()
                || key_columns.is_empty()
            {
                return;
            }
            let key = event.keystroke.key.as_str();
            if key == "left" || key == "right" {
                let column = if key == "left" {
                    selected_column.saturating_sub(1)
                } else {
                    selected_column
                        .saturating_add(1)
                        .min(key_columns.len().saturating_sub(1))
                };
                if let Some(row) = selected_position.and_then(|position| key_rows.get(position)) {
                    super::uniform_collection::emit_cell_change(
                        &runtime,
                        window_id,
                        cell_change_event.as_deref(),
                        &row.id,
                        &key_columns[column].id,
                    );
                    cx.stop_propagation();
                }
                return;
            }

            let Some(position) = key_target(key, &key_rows, selected_position, total_count) else {
                return;
            };
            let row = &key_rows[position];
            super::uniform_collection::emit_change(
                &runtime,
                window_id,
                change_event.as_deref(),
                &row.id,
            );
            super::uniform_collection::emit_cell_change(
                &runtime,
                window_id,
                cell_change_event.as_deref(),
                &row.id,
                &key_columns[selected_column].id,
            );
            if super::uniform_collection::activates(event, &key_focus, window) {
                super::uniform_collection::emit_change(
                    &runtime,
                    window_id,
                    activate_event.as_deref(),
                    &row.id,
                );
            }
            key_scroll.scroll_to_item(row.index, gpui::ScrollStrategy::Nearest);
            window.refresh();
            cx.stop_propagation();
        })
        .children(
            covered
                .as_ref()
                .map(crate::element::scroll::Content::before),
        )
        .child(viewport)
        .children(covered.as_ref().map(crate::element::scroll::Content::after))
        .children(scrollbar)
        .child(super::uniform_collection::frame_end(
            super::uniform_collection::CollectionKind::DataTable,
            node.id,
            context.cx,
        ))
        .into_any_element()
}

#[cfg(feature = "components")]
struct Header<'a> {
    sort_column: Option<&'a str>,
    sort_direction: Option<&'a str>,
    sort_event: Option<&'a str>,
    /// The sort arrow is drawn (`sort_arrow`) rather than a character of the name's text.
    icon: bool,
    height: f32,
    cell_padding: f32,
    arrow_scale: f32,
    background: gpui::Hsla,
    foreground: gpui::Hsla,
    border: gpui::Hsla,
}

/// The drawn sort arrow, in template points, and what it leaves free after the name.
#[cfg(feature = "components")]
const ARROW_SIZE: (f32, f32) = (8.0, 7.0);
#[cfg(feature = "components")]
const ARROW_GAP: f32 = 6.0;

#[cfg(feature = "components")]
fn sort_arrow(ascending: bool, scale: f32, color: gpui::Hsla) -> impl gpui::IntoElement {
    use gpui::Styled;

    let (width, height) = ARROW_SIZE;
    gpui::canvas(
        |_bounds, _window, _cx| (),
        move |bounds, _prepaint, window, _cx| {
            let (tip, base) = if ascending {
                (bounds.top(), bounds.bottom())
            } else {
                (bounds.bottom(), bounds.top())
            };
            let mut path = gpui::PathBuilder::fill();
            path.move_to(gpui::point(bounds.center().x, tip));
            path.line_to(gpui::point(bounds.right(), base));
            path.line_to(gpui::point(bounds.left(), base));
            path.close();
            if let Ok(path) = path.build() {
                window.paint_path(path, color);
            }
        },
    )
    .flex_none()
    .ml(gpui::px(ARROW_GAP * scale))
    .w(gpui::px(width * scale))
    .h(gpui::px(height * scale))
}

#[cfg(feature = "components")]
fn render_header(
    columns: &[TableColumn],
    header: &Header<'_>,
    runtime: &crate::SharedRuntime,
    window_id: u64,
) -> gpui::AnyElement {
    use crate::element::apply_generated_render_styles;
    use gpui::{
        InteractiveElement, IntoElement, ParentElement, Role, StatefulInteractiveElement, Styled,
    };

    let mut row = gpui::div()
        .id(format!("gpui-elixir-table-header-{window_id}"))
        .h(gpui::px(header.height.max(1.0)))
        .flex_none()
        .flex()
        .role(Role::Row)
        .aria_row_index(1)
        .bg(header.background)
        .border_b_1()
        .border_color(header.border);
    for (index, column) in columns.iter().enumerate() {
        // Whether the table is sorted by this column, and then whether ascending.
        let sorted = match header.sort_direction {
            _other if header.sort_column != Some(column.id.as_str()) => None,
            Some("ascending") => Some(true),
            Some("descending") => Some(false),
            _other => None,
        };
        let (label, arrow) = match sorted {
            Some(ascending) if header.icon => (column.label.clone(), Some(ascending)),
            Some(true) => (format!("{} ▲", column.label), None),
            Some(false) => (format!("{} ▼", column.label), None),
            None => (column.label.clone(), None),
        };
        let cell = align_cell(
            apply_generated_render_styles(gpui::div(), column.style.clone())
                .w(gpui::px(column.width))
                .h_full()
                .flex_none()
                .items_center()
                .px(gpui::px(header.cell_padding))
                .text_color(header.foreground),
            &column.align,
        );
        let mut cell = cell
            .id(format!(
                "gpui-elixir-table-header-{window_id}-{}",
                column.id
            ))
            .role(Role::ColumnHeader)
            .aria_column_index(index.saturating_add(1))
            .child(label);
        if let Some(ascending) = arrow {
            cell = cell
                .aria_description(if ascending {
                    "Sorted ascending"
                } else {
                    "Sorted descending"
                })
                .child(sort_arrow(ascending, header.arrow_scale, header.foreground));
        }
        if column.sortable {
            let runtime = runtime.clone();
            let event = header.sort_event.map(str::to_string);
            let column_id = column.id.clone();
            cell = cell.cursor(gpui::CursorStyle::PointingHand).on_click(
                move |_event, _window, _cx| {
                    super::uniform_collection::emit_change(
                        &runtime,
                        window_id,
                        event.as_deref(),
                        &column_id,
                    );
                },
            );
        }
        row = row.child(cell);
    }
    row.into_any_element()
}

#[cfg(feature = "components")]
fn render_visible_rows(
    root: &mut crate::ElixirRoot,
    table: &VisibleTable,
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
    let Some(component) = root.components.data_table_mut(&table.id) else {
        return Vec::new();
    };
    let requested_range = range.start.saturating_sub(table.overscan)
        ..range
            .end
            .saturating_add(table.overscan)
            .min(table.total_count);
    super::uniform_collection::schedule_range(
        &mut component.collection,
        super::uniform_collection::CollectionKind::DataTable,
        &table.id,
        requested_range,
        table.range_event.as_deref(),
        &runtime,
        window_id,
        window,
        cx,
    );

    let mut active_input_ids = std::mem::take(&mut component.collection.active_input_ids);
    let mut rendered = Vec::new();
    for index in range {
        let row = index
            .checked_sub(table.offset)
            .and_then(|local_index| table.rows.get(local_index))
            .cloned();
        let Some(row) = row else {
            rendered.push(
                gpui::div()
                    .h(gpui::px(table.item_height))
                    .w(gpui::px(table.content_width))
                    .into_any_element(),
            );
            continue;
        };

        let selected = table.selected.as_deref() == Some(row.id.as_str());
        let row_id = row.id.clone();
        let row_disabled = row.disabled;
        let observer = crate::element::item_observer(
            row.index,
            &row.id,
            "ui_table_row",
            !row_disabled,
            &runtime,
            window_id,
        );
        // The row's own colour for its line, unless the application gives the selected one's.
        let border = table
            .selected_border
            .filter(|_color| selected)
            .or_else(|| row.style.border_color.map(|color| gpui::rgba(color).into()))
            .unwrap_or(table.border);
        let mut row_element = apply_generated_render_styles(gpui::div(), row.style)
            .id(format!(
                "gpui-elixir-table-row-{window_id}-{}-{row_id}",
                table.id
            ))
            .w(gpui::px(table.content_width))
            .h(gpui::px(table.item_height))
            .flex()
            .role(Role::Row)
            .aria_row_index(index.saturating_add(2))
            .aria_selected(selected)
            .border_b_1()
            .border_color(border)
            .children(observer);
        if selected {
            row_element = row_element
                .bg(table.selected_background)
                .text_color(table.selected_foreground)
                .aria_active_descendant();
        }

        let cells = row.cells.into_iter().zip(row.cell_indexes);
        for (column_index, (column, (cell, cell_index))) in
            table.columns.iter().zip(cells).enumerate()
        {
            let cell_child = {
                let mut cell_context = ElementRenderContext {
                    runtime: runtime.clone(),
                    window_id,
                    acknowledged_events,
                    next_element_id: 0,
                    tree_index: cell_index,
                    id_namespace: format!("table-{}-{}-{}", table.id, row_id, column.id),
                    active_input_ids: &mut active_input_ids,
                    input_entities: &mut component.collection.input_entities,
                    components: &mut component.collection.components,
                    window,
                    cx,
                    radio_group: None,
                    scroll_reveal: None,
                    said: None,
                    item_clicks: Some(component.collection.clicks.clone()),
                };
                cell.render(&mut cell_context)
            };
            let runtime = runtime.clone();
            let change_event = table.change_event.clone();
            let activate_event = table.activate_event.clone();
            let cell_change_event = table.cell_change_event.clone();
            let event_row = row_id.clone();
            let event_column = column.id.clone();
            let focus = component.collection.focus_handle.clone();
            let clicks = component.collection.clicks.clone();
            let cell_element = align_cell(
                gpui::div()
                    .w(gpui::px(column.width))
                    .h_full()
                    .flex_none()
                    .items_center()
                    .px(gpui::px(table.cell_padding)),
                &column.align,
            );
            let mut cell_element = cell_element
                .id(format!(
                    "gpui-elixir-table-cell-{window_id}-{}-{row_id}-{}",
                    table.id, column.id
                ))
                .role(Role::GridCell)
                .aria_column_index(column_index.saturating_add(1))
                .child(cell_child);
            if !row_disabled {
                let select_runtime = runtime.clone();
                let select_row = event_row.clone();
                let select =
                    std::rc::Rc::new(move |window: &mut gpui::Window, cx: &mut gpui::App| {
                        focus.focus(window, cx);
                        super::uniform_collection::emit_change(
                            &select_runtime,
                            window_id,
                            change_event.as_deref(),
                            &select_row,
                        );
                        super::uniform_collection::emit_cell_change(
                            &select_runtime,
                            window_id,
                            cell_change_event.as_deref(),
                            &select_row,
                            &event_column,
                        );
                    });
                let a11y_select = select.clone();
                cell_element = cell_element
                    .cursor(gpui::CursorStyle::PointingHand)
                    // Without it a screen reader's click is a press at the cell's middle,
                    // which a control there would take.
                    .on_a11y_action(AccessibleAction::Click, move |_data, window, cx| {
                        a11y_select(window, cx);
                    })
                    .on_click(move |event, window, cx| {
                        let Some(double) = clicks.click(&event_row, event.click_count()) else {
                            return;
                        };
                        select(window, cx);
                        if double {
                            super::uniform_collection::emit_change(
                                &runtime,
                                window_id,
                                activate_event.as_deref(),
                                &event_row,
                            );
                        }
                    });
            }
            row_element = row_element.child(cell_element);
        }
        rendered.push(row_element.into_any_element());
    }

    component.collection.active_input_ids = active_input_ids;
    rendered
}

#[cfg(feature = "components")]
fn align_cell(mut cell: gpui::Div, align: &str) -> gpui::Div {
    use gpui::Styled;

    cell = cell.flex();
    match align {
        "right" => cell.justify_end(),
        "center" => cell.justify_center(),
        _other => cell.justify_start(),
    }
}

#[cfg(feature = "components")]
fn key_target(
    key: &str,
    rows: &[TableKey],
    selected: Option<usize>,
    total_count: usize,
) -> Option<usize> {
    super::uniform_collection::linear_key_target(
        key,
        rows,
        selected,
        total_count,
        |row| row.index,
        |row| row.disabled,
    )
}

#[cfg(not(feature = "components"))]
pub(crate) fn render(
    _element_id: usize,
    node: DataTableComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    render_component_fallback(node.style, node.label, node.children, context)
}

#[cfg(feature = "components")]
pub(crate) fn render_column(
    node: TableColumnComponentNode,
    _context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement};

    crate::element::apply_generated_render_styles(gpui::div(), node.style)
        .child(node.label)
        .into_any_element()
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_column(
    node: TableColumnComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    render_component_fallback(node.style, Some(node.label), Vec::new(), context)
}

#[cfg(feature = "components")]
pub(crate) fn render_row(
    node: TableRowComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement};

    let children = node
        .children
        .into_iter()
        .map(|child| child.render(context))
        .collect::<Vec<_>>();
    crate::element::apply_generated_render_styles(gpui::div(), node.style)
        .children(children)
        .into_any_element()
}

#[cfg(not(feature = "components"))]
pub(crate) fn render_row(
    node: TableRowComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    render_component_fallback(node.style, None, node.children, context)
}
