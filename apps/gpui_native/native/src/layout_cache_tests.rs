//! The patched taffy's measure cache (`compat/taffy`, `Cache::store`): a layout measures
//! its content a bounded number of times however deeply it is nested. Taffy 0.13's cache
//! kept one entry per kind of query, so nested column flex containers measured their
//! content twice as often per level and a 20-deep column took seconds to lay out.

use crate::gpui::{
    self, App, Bounds, Element, ElementId, GlobalElementId, InspectorElementId, IntoElement,
    LayoutId, ParentElement, Pixels, Style, Styled, Window,
};
use std::{cell::Cell, panic::Location, rc::Rc};

/// A leaf that counts how often layout measures it, as text is measured.
struct Measured(Rc<Cell<usize>>);

impl IntoElement for Measured {
    type Element = Self;

    fn into_element(self) -> Self {
        self
    }
}

impl Element for Measured {
    type RequestLayoutState = ();
    type PrepaintState = ();

    fn id(&self) -> Option<ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _id: Option<&GlobalElementId>,
        _inspector_id: Option<&InspectorElementId>,
        window: &mut Window,
        _cx: &mut App,
    ) -> (LayoutId, ()) {
        let measures = self.0.clone();
        let layout_id = window.request_measured_layout(Style::default(), move |_, _, _, _| {
            measures.set(measures.get() + 1);
            gpui::size(gpui::px(40.), gpui::px(16.))
        });
        (layout_id, ())
    }

    fn prepaint(
        &mut self,
        _id: Option<&GlobalElementId>,
        _inspector_id: Option<&InspectorElementId>,
        _bounds: Bounds<Pixels>,
        _request_layout: &mut (),
        _window: &mut Window,
        _cx: &mut App,
    ) {
    }

    fn paint(
        &mut self,
        _id: Option<&GlobalElementId>,
        _inspector_id: Option<&InspectorElementId>,
        _bounds: Bounds<Pixels>,
        _request_layout: &mut (),
        _prepaint: &mut (),
        _window: &mut Window,
        _cx: &mut App,
    ) {
    }
}

/// Styles a container `div`.
type Container = fn(gpui::Div) -> gpui::Div;

/// How often a frame measures a leaf inside `depth` nested containers that `container` styles.
fn measures(cx: &mut gpui::VisualTestContext, depth: usize, container: Container) -> usize {
    let count = Rc::new(Cell::new(0));
    let leaf = count.clone();
    cx.draw(
        gpui::point(gpui::px(0.), gpui::px(0.)),
        gpui::size(gpui::px(400.), gpui::px(400.)),
        move |_window, _cx| {
            (0..depth).fold(Measured(leaf).into_any_element(), |child, _| {
                container(gpui::div()).child(child).into_any_element()
            })
        },
    );
    count.get()
}

#[gpui::test]
fn nested_flex_containers_measure_their_content_a_bounded_number_of_times(
    cx: &mut gpui::TestAppContext,
) {
    let cx = cx.add_empty_window();
    let containers: [(&str, Container); 4] = [
        ("flex-col", |div| div.flex().flex_col()),
        ("flex-row", |div| div.flex().flex_row()),
        ("flex-col with padding and border", |div| {
            div.flex().flex_col().p_1().border_1()
        }),
        ("block", |div| div),
    ];
    for (name, container) in containers {
        let shallow = measures(cx, 4, container);
        // Taffy 0.13 measured the leaf 2^16 times here.
        let deep = measures(cx, 16, container);
        assert!(
            deep <= shallow + 4,
            "{name}: the leaf was measured {shallow} times 4 deep, {deep} times 16 deep"
        );
    }
}
