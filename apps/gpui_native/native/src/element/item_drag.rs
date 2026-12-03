//! Application-owned drag and drop between containers in one window.
//!
//! A container with `drag_id` becomes a drag source; a container with a stable
//! `id` and `phx-item-drag-over` or `phx-item-drop` becomes a drop target. The
//! native display owns the pointer session and the drag preview, while the
//! application decides what a drop means (reorder, move into a group, ...).

use crate::*;

/// Last drop position reported in a window, so a drop reports the same side
/// the application last rendered as its insertion marker.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct ItemDragHover {
    drag_id: String,
    target_id: String,
    side: &'static str,
}

/// Drag source declaration taken from a container node.
pub(crate) struct ItemDragSource {
    pub(crate) drag_id: String,
    pub(crate) label: Option<String>,
    pub(crate) start_event: Option<String>,
    pub(crate) end_event: Option<String>,
}

/// Drop target declaration taken from a container node.
pub(crate) struct ItemDropTarget {
    pub(crate) target_id: String,
    pub(crate) vertical: bool,
    pub(crate) over_event: Option<String>,
    pub(crate) drop_event: Option<String>,
}

/// Payload carried by GPUI's active drag.
#[derive(Clone)]
pub(crate) struct ItemDrag {
    window_id: u64,
    drag_id: String,
}

/// Drag preview that follows the pointer. Dropping the preview entity ends the
/// drag session, whether or not a target accepted it.
struct ItemDragPreview {
    label: String,
    runtime: SharedRuntime,
    window_id: u64,
    drag_id: String,
    end_event: Option<String>,
}

impl gpui::Render for ItemDragPreview {
    fn render(
        &mut self,
        _window: &mut gpui::Window,
        _cx: &mut gpui::Context<Self>,
    ) -> impl gpui::IntoElement {
        use gpui::{ParentElement, Styled};

        gpui::div()
            .px_3()
            .py_1()
            .rounded_md()
            .bg(gpui::rgba(0x17191ce6))
            .text_color(gpui::rgb(0xffffff))
            .text_sm()
            .child(self.label.clone())
    }
}

impl Drop for ItemDragPreview {
    fn drop(&mut self) {
        if let Ok(mut hover) = self.runtime.item_drag_hover.lock() {
            hover.remove(&self.window_id);
        }
        if let Some(event) = self.end_event.take() {
            push_item_event(
                &self.runtime,
                self.window_id,
                InputKind::ItemDragEnd,
                event,
                vec![std::mem::take(&mut self.drag_id)],
            );
        }
    }
}

fn push_item_event(
    runtime: &SharedRuntime,
    window_id: u64,
    kind: InputKind,
    event: String,
    value: Vec<String>,
) {
    let _ = push_event(
        runtime,
        NativeEvent::Input {
            kind,
            window_id,
            event,
            value: Some(EventValue::Strings(value)),
        },
    );
}

/// Which half of the target the pointer is over: `before` is the left (or top)
/// half, `after` the right (or bottom) half.
pub(crate) fn drop_side(
    bounds: gpui::Bounds<gpui::Pixels>,
    position: gpui::Point<gpui::Pixels>,
    vertical: bool,
) -> &'static str {
    let center = bounds.center();
    let before = if vertical {
        position.y < center.y
    } else {
        position.x < center.x
    };
    if before {
        "before"
    } else {
        "after"
    }
}

pub(crate) fn apply_item_drag_source(
    element: gpui::Stateful<gpui::Div>,
    source: ItemDragSource,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::Stateful<gpui::Div> {
    use gpui::{AppContext, StatefulInteractiveElement};

    let ItemDragSource {
        drag_id,
        label,
        start_event,
        end_event,
    } = source;
    let payload = ItemDrag {
        window_id,
        drag_id: drag_id.clone(),
    };

    element.on_drag(payload, move |drag, _offset, _window, cx| {
        if let Some(event) = start_event.clone() {
            push_item_event(
                &runtime,
                window_id,
                InputKind::ItemDragStart,
                event,
                vec![drag.drag_id.clone()],
            );
        }
        cx.new(|_cx| ItemDragPreview {
            label: label.clone().unwrap_or_else(|| drag_id.clone()),
            runtime: runtime.clone(),
            window_id,
            drag_id: drag.drag_id.clone(),
            end_event: end_event.clone(),
        })
    })
}

pub(crate) fn apply_item_drop_target(
    element: gpui::Div,
    target: ItemDropTarget,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::Div {
    use gpui::InteractiveElement;

    let ItemDropTarget {
        target_id,
        vertical,
        over_event,
        drop_event,
    } = target;
    let hover_runtime = runtime.clone();
    let hover_target = target_id.clone();

    let element = element.on_drag_move::<ItemDrag>(move |event, _window, cx| {
        let drag = event.drag(cx);
        if drag.window_id != window_id || !event.bounds.contains(&event.event.position) {
            return;
        }

        let hover = ItemDragHover {
            drag_id: drag.drag_id.clone(),
            target_id: hover_target.clone(),
            side: drop_side(event.bounds, event.event.position, vertical),
        };
        let changed = hover_runtime
            .item_drag_hover
            .lock()
            .map(|mut known| known.insert(window_id, hover.clone()).as_ref() != Some(&hover))
            .unwrap_or(false);

        if let (true, Some(event)) = (changed, over_event.clone()) {
            push_item_event(
                &hover_runtime,
                window_id,
                InputKind::ItemDragOver,
                event,
                vec![hover.drag_id, hover.target_id, hover.side.to_string()],
            );
        }
    });

    element.on_drop::<ItemDrag>(move |drag, _window, _cx| {
        if drag.window_id != window_id {
            return;
        }
        let side = runtime
            .item_drag_hover
            .lock()
            .ok()
            .and_then(|mut known| known.remove(&window_id))
            .filter(|hover| hover.target_id == target_id && hover.drag_id == drag.drag_id)
            .map_or("after", |hover| hover.side);

        if let Some(event) = drop_event.clone() {
            push_item_event(
                &runtime,
                window_id,
                InputKind::ItemDrop,
                event,
                vec![drag.drag_id.clone(), target_id.clone(), side.to_string()],
            );
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gpui::{bounds, point, px, size};

    #[test]
    fn drop_side_splits_targets_at_their_center() {
        let target = bounds(point(px(100.), px(50.)), size(px(160.), px(210.)));

        assert_eq!(
            drop_side(target, point(px(120.), px(200.)), false),
            "before"
        );
        assert_eq!(drop_side(target, point(px(200.), px(60.)), false), "after");
        assert_eq!(drop_side(target, point(px(240.), px(60.)), true), "before");
        assert_eq!(drop_side(target, point(px(110.), px(250.)), true), "after");
    }

    #[test]
    fn ending_a_drag_clears_hover_and_reports_the_source() {
        let runtime = std::sync::Arc::new(crate::runtime::RuntimeState::new());
        runtime.item_drag_hover.lock().unwrap().insert(
            4,
            ItemDragHover {
                drag_id: "page-2".into(),
                target_id: "page-5".into(),
                side: "before",
            },
        );

        drop(ItemDragPreview {
            label: "2 pages".into(),
            runtime: runtime.clone(),
            window_id: 4,
            drag_id: "page-2".into(),
            end_event: Some("page_drag_ended".into()),
        });

        assert!(runtime.item_drag_hover.lock().unwrap().is_empty());
        let events = runtime.events.lock().unwrap();
        assert!(matches!(
            events.as_slice(),
            [NativeEvent::Input {
                kind: InputKind::ItemDragEnd,
                window_id: 4,
                event,
                value: Some(EventValue::Strings(value)),
            }] if event == "page_drag_ended" && value == &vec!["page-2".to_string()]
        ));
    }
}
