use crate::*;

pub(crate) mod component;
#[cfg(feature = "components")]
pub(crate) mod component_registry;
#[cfg(feature = "components")]
pub(crate) mod controlled;
pub(crate) mod event;
#[cfg(feature = "real-gpui")]
pub(crate) mod item_drag;
#[cfg(feature = "real-gpui")]
pub(crate) mod pointer;
#[cfg(feature = "real-gpui")]
pub(crate) mod radio_group;
#[cfg(feature = "real-gpui")]
pub(crate) mod scroll;
#[cfg(feature = "real-gpui")]
pub(crate) mod state_style;
#[cfg(feature = "real-gpui")]
pub(crate) mod tooltip;

use event::{apply_click_event, apply_input_events};
#[cfg(feature = "real-gpui")]
pub(crate) use state_style::{group_value, states_value, InteractionProbe, StateStyles};

#[cfg(feature = "real-gpui")]
pub(crate) struct ElementRenderContext<'a, 'cx> {
    pub(crate) runtime: SharedRuntime,
    pub(crate) window_id: u64,
    /// The sequence of the last event the view had handled when it rendered this tree
    /// (`ControlledBinding::reconcile`). Only the components read it.
    #[cfg_attr(not(feature = "components"), allow(dead_code))]
    pub(crate) acknowledged_events: u64,
    pub(crate) next_element_id: usize,
    pub(crate) id_namespace: String,
    pub(crate) active_input_ids: &'a mut HashSet<String>,
    pub(crate) input_entities: &'a mut HashMap<String, gpui::Entity<NativeTextInput>>,
    #[cfg(feature = "components")]
    pub(crate) components: &'a mut component_registry::ComponentRegistry,
    pub(crate) window: &'a mut gpui::Window,
    pub(crate) cx: &'a mut gpui::Context<'cx, ElixirRoot>,
    /// The radios of the group element being rendered, if any (`radio_group`).
    pub(crate) radio_group: Option<std::rc::Rc<radio_group::RadioGroup>>,
    /// The element id the `<scroll>` being rendered was asked to scroll into view
    /// (`scroll_to`), and that scroll container.
    pub(crate) scroll_reveal: Option<(String, scroll::SharedScroll)>,
    /// While a screen reader is connected, what the name of the nearest accessibility node
    /// around what renders now says (a button named by its text, a heading, a status): a
    /// text run whose text it says gets no node of its own, so it isn't read twice (as
    /// the inspector's `aria_snapshot` leaves it out). `None` outside any named node.
    pub(crate) said: Option<String>,
}

#[cfg(feature = "real-gpui")]
impl ElementRenderContext<'_, '_> {
    fn allocate_element_id(&mut self) -> usize {
        let element_id = self.next_element_id;
        self.next_element_id += 1;
        element_id
    }

    /// A component's length attribute (a row height, a panel size, an offset) in window
    /// points at the display's UI scale, as style lengths are (`crate::ui_scale`).
    pub(crate) fn points(&self, value: f64) -> f32 {
        value as f32 * self.runtime.ui_scale()
    }
}

#[cfg(feature = "real-gpui")]
impl ElementNode {
    pub(crate) fn empty_root() -> Self {
        Self::Div(ContainerNode::plain_div(StyleAttrs::default(), Vec::new()))
    }

    pub(crate) fn render(self, context: &mut ElementRenderContext<'_, '_>) -> gpui::AnyElement {
        let element_id = context.allocate_element_id();
        let inspecting = context.runtime.inspector.enabled();
        let (runtime, window_id) = (context.runtime.clone(), context.window_id);
        let observe = move |meta| crate::inspect::element_observer(meta, runtime, window_id);

        match self {
            Self::Viewport(node) => render_viewport_primitive(node.children, context),
            Self::Text(node) => {
                let displayed = node.style.display.as_deref() != Some("none");
                let mut element = apply_generated_render_styles(gpui::div(), node.style);
                let text = gpui::SharedString::from(node.text);
                let full_text = inspecting.then(|| text.to_string());
                // An accessibility node of its own while a screen reader is connected,
                // unless the node around it already says its text.
                let accessible = (displayed && context.window.is_a11y_active())
                    .then(|| accessible_text(&text, context.said.as_deref()))
                    .flatten()
                    .map(|value| (format!("{}-text-{element_id}", context.id_namespace), value));
                let styled_text = gpui::StyledText::new(text);
                let observer = full_text.map(|full_text| {
                    use gpui::Styled;

                    let mut meta = crate::inspect::InspectMeta::leaf(
                        element_id,
                        "text",
                        None,
                        Some(full_text),
                    );
                    // A text run's own background is what its text is drawn on.
                    meta.background =
                        crate::inspect::background_of(element.style().background.as_ref());
                    // What it draws of its text: shorter when `truncate` cut it.
                    meta.drawn = Some(styled_text.layout().clone());
                    observe(meta)
                });
                render_text_primitive(element, styled_text, observer, accessible)
            }
            Self::Image(node) => {
                let observer = inspecting.then(|| {
                    let meta = crate::inspect::InspectMeta::leaf(
                        element_id,
                        "img",
                        node.label.clone(),
                        None,
                    );
                    observe(meta)
                });
                render_image_primitive(
                    node.image,
                    node.style,
                    node.label,
                    format!("{}-image-{element_id}", context.id_namespace),
                    context,
                    observer,
                )
            }
            Self::Input(input) => render_input_primitive(element_id, input, context),
            Self::AnchoredLayer(layer) => render_anchored_layer_primitive(layer, context),
            Self::TextSurface(surface) => {
                render_text_surface_primitive(element_id, surface, context)
            }
            Self::Div(node) => render_container_primitive(element_id, node, context),
            component => {
                // A component takes exactly the tree positions of its nodes, however many
                // elements it draws (a sidebar's items are gpui-component's, a virtual
                // list's render as they come into view): what follows it stands where the
                // tree has it.
                let end = element_id + component.tree_len();
                let element = render_generated_component_node(component, element_id, context);
                debug_assert!(
                    context.next_element_id <= end,
                    "a component numbered {} elements past its {} tree positions",
                    context.next_element_id - end,
                    end - element_id,
                );
                context.next_element_id = end;
                element
            }
        }
    }
}

/// Tree positions (`InspectElement::index`): `GPUI.Inspector.Model` matches the layout to
/// the rendered tree by them, so every element is numbered where its node stands in the
/// tree. A component that renders its children's children itself (a popover's trigger),
/// draws them as something else (a sidebar's items) or renders them lazily (a virtual
/// list's items, each with a context of its own) numbers them from where they stand.
#[cfg(feature = "real-gpui")]
impl ElementNode {
    /// How many tree positions the node and everything inside it take: one each, in the
    /// pre-order `render` numbers them in (as `GPUI.Inspector.Model` numbers the tree).
    pub(crate) fn tree_len(&self) -> usize {
        1 + self.children().iter().map(Self::tree_len).sum::<usize>()
    }

    #[cfg(feature = "components")]
    fn children(&self) -> &[ElementNode] {
        match self {
            Self::Viewport(node) => &node.children,
            Self::Div(node) => &node.children,
            Self::AnchoredLayer(node) => &node.children,
            Self::EdgeFadeComponent(node) => &node.children,
            Self::FrostComponent(node) => &node.children,
            Self::DropTargetComponent(node) => &node.children,
            Self::SplitComponent(node) => &node.children,
            Self::PanZoomComponent(node) => &node.children,
            Self::ButtonComponent(node) => &node.children,
            Self::PopoverComponent(node) => &node.children,
            Self::PopoverTriggerComponent(node) => &node.children,
            Self::PopoverContentComponent(node) => &node.children,
            Self::TooltipComponent(node) => &node.children,
            Self::TooltipTriggerComponent(node) => &node.children,
            Self::DialogComponent(node) => &node.children,
            Self::DialogTriggerComponent(node) => &node.children,
            Self::DialogContentComponent(node) => &node.children,
            Self::DropdownMenuComponent(node) => &node.children,
            Self::DropdownMenuTriggerComponent(node) => &node.children,
            Self::CheckboxComponent(node) => &node.children,
            Self::AccordionComponent(node) => &node.children,
            Self::AccordionItemComponent(node) => &node.children,
            Self::VirtualListComponent(node) => &node.children,
            Self::VirtualListItemComponent(node) => &node.children,
            Self::VirtualCollectionComponent(node) => &node.children,
            Self::VirtualItemComponent(node) => &node.children,
            Self::DataTableComponent(node) => &node.children,
            Self::TableRowComponent(node) => &node.children,
            Self::TreeComponent(node) => &node.children,
            Self::TreeItemComponent(node) => &node.children,
            Self::CodeViewerComponent(node) => &node.children,
            Self::SidebarComponent(node) => &node.children,
            Self::SidebarHeaderComponent(node) => &node.children,
            Self::SidebarGroupComponent(node) => &node.children,
            Self::SidebarMenuComponent(node) => &node.children,
            Self::StatusBarComponent(node) => &node.children,
            Self::StatusItemComponent(node) => &node.children,
            Self::TextSurface(_)
            | Self::Input(_)
            | Self::PaintComponent(_)
            | Self::ProgressComponent(_)
            | Self::DropdownMenuItemComponent(_)
            | Self::InputComponent(_)
            | Self::SelectComponent(_)
            | Self::ComboboxComponent(_)
            | Self::SwitchComponent(_)
            | Self::RadioGroupComponent(_)
            | Self::RichTextComponent(_)
            | Self::TableColumnComponent(_)
            | Self::CodeLineComponent(_)
            | Self::SidebarItemComponent(_)
            | Self::SeparatorComponent(_)
            | Self::TabsComponent(_)
            | Self::SliderComponent(_)
            | Self::Image(_)
            | Self::Text(_) => &[],
        }
    }

    #[cfg(not(feature = "components"))]
    fn children(&self) -> &[ElementNode] {
        match self {
            Self::Viewport(node) => &node.children,
            Self::Div(node) => &node.children,
            Self::AnchoredLayer(node) => &node.children,
            Self::EdgeFadeComponent(node) => &node.children,
            Self::FrostComponent(node) => &node.children,
            Self::TextSurface(_)
            | Self::Input(_)
            | Self::PaintComponent(_)
            | Self::Image(_)
            | Self::Text(_) => &[],
        }
    }
}

#[cfg(feature = "real-gpui")]
impl ElementRenderContext<'_, '_> {
    /// Numbers what renders next from inside the node at tree position `index`: for a
    /// component that renders a child component's children itself, not through
    /// `ElementNode::render` (a popover's trigger, a sidebar's header).
    #[cfg(feature = "components")]
    pub(crate) fn enter(&mut self, index: usize) {
        self.next_element_id = index + 1;
    }

    /// Renders `node`, a child at tree position `index` of the component rendering it.
    #[cfg(feature = "components")]
    pub(crate) fn render_at(&mut self, index: usize, node: ElementNode) -> gpui::AnyElement {
        self.next_element_id = index;
        node.render(self)
    }

    /// Runs `render` with `said` set to `label` while a screen reader is connected,
    /// restoring the outer `said` afterwards: for components that draw their children
    /// inside a named accessibility node themselves (a button, a checkbox, an overlay
    /// trigger).
    #[cfg(feature = "components")]
    pub(crate) fn render_inside_control<R>(
        &mut self,
        label: &str,
        render: impl FnOnce(&mut Self) -> R,
    ) -> R {
        let outer = self
            .window
            .is_a11y_active()
            .then(|| self.said.replace(label.to_string()));
        let rendered = render(self);
        if let Some(outer) = outer {
            self.said = outer;
        }
        rendered
    }
}

/// The tree position of each of `children`, the children of the node at `index`.
#[cfg(feature = "components")]
pub(crate) fn child_positions(index: usize, children: &[ElementNode]) -> Vec<usize> {
    let mut next = index + 1;
    children
        .iter()
        .map(|child| {
            let position = next;
            next += child.tree_len();
            position
        })
        .collect()
}

/// Records a lazily rendered item (a virtual list's row) at tree position `index`: its
/// element, a child of the item's own `div`, reports that div's bounds.
#[cfg(feature = "components")]
pub(crate) fn item_observer(
    index: usize,
    id: &str,
    tag: &str,
    clickable: bool,
    runtime: &SharedRuntime,
    window_id: u64,
) -> Option<gpui::AnyElement> {
    runtime.inspector.enabled().then(|| {
        let meta = crate::inspect::InspectMeta {
            id: Some(id.to_string()),
            features: if clickable {
                vec!["click".to_string()]
            } else {
                Vec::new()
            },
            ..crate::inspect::InspectMeta::leaf(index, tag, None, None)
        };
        crate::inspect::element_observer(meta, runtime.clone(), window_id)
    })
}

/// Records a lazily rendering collection at tree position `index`, scrolled by `scroll`
/// (feature `scroll_x` when it scrolls sideways too, as a data table's columns do) and,
/// when it takes keyboard focus, focused through `focus`. Its element is its first
/// child, so it is recorded before (under) its items.
#[cfg(feature = "components")]
pub(crate) fn collection_observer(
    index: usize,
    id: &str,
    tag: &str,
    scroll: crate::inspect::InspectScroll,
    focus: Option<gpui::FocusHandle>,
    context: &ElementRenderContext<'_, '_>,
) -> Option<gpui::AnyElement> {
    context.runtime.inspector.enabled().then(|| {
        let mut features = vec!["scroll".to_string()];
        if matches!(scroll, crate::inspect::InspectScroll::Grid { .. }) {
            features.push("scroll_x".to_string());
        }
        if focus.is_some() {
            features.push("focus".to_string());
        }
        let meta = crate::inspect::InspectMeta {
            id: Some(id.to_string()),
            features,
            focus,
            scroll: Some(scroll),
            ..crate::inspect::InspectMeta::leaf(index, tag, None, None)
        };
        crate::inspect::element_observer(meta, context.runtime.clone(), context.window_id)
    })
}

#[cfg(feature = "real-gpui")]
impl ContainerNode {
    /// A styled `div` with children and no interactive behavior.
    pub(crate) fn plain_div(style: StyleAttrs, children: Vec<ElementNode>) -> Self {
        ContainerNode {
            tag: GeneratedElementTag::Div,
            style,
            id: None,
            accessibility: AccessibilitySemantics::default(),
            children,
            click: None,
            bounds_change: None,
            focus_request: 0,
            focus: None,
            blur: None,
            motion_request: 0,
            motion_duration: 180,
            motion_delay: 0,
            motion_easing: "ease_out".to_string(),
            motion_policy: "respect_system".to_string(),
            motion_from_opacity: 1.0,
            motion_from_x: 0.0,
            motion_from_y: 0.0,
            window_control: None,
            drag_id: None,
            drag_label: None,
            drag_image: None,
            drop_axis: "horizontal".to_string(),
            item_drag_start: None,
            item_drag_end: None,
            item_drag_over: None,
            item_drop: None,
            pointer: None,
            title: None,
            scroll: None,
            scrollbar: true,
            scroll_request: 0,
            scroll_top: None,
            scroll_to: None,
        }
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_anchored_layer_primitive(
    layer: AnchoredLayerNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{
        anchored, deferred, point, px, Anchor, AnchoredPositionMode, IntoElement, ParentElement,
    };

    let _stable_id = layer.id;
    let anchor = match layer.anchor.as_str() {
        "top_right" => Anchor::TopRight,
        "bottom_left" => Anchor::BottomLeft,
        "bottom_right" => Anchor::BottomRight,
        "top_center" => Anchor::TopCenter,
        "bottom_center" => Anchor::BottomCenter,
        "left_center" => Anchor::LeftCenter,
        "right_center" => Anchor::RightCenter,
        _ => Anchor::TopLeft,
    };
    let mut element = anchored()
        .anchor(anchor)
        .position_mode(if layer.position_mode == "window" {
            AnchoredPositionMode::Window
        } else {
            AnchoredPositionMode::Local
        })
        .offset(point(
            px(context.points(layer.offset_x)),
            px(context.points(layer.offset_y)),
        ));
    if let (Some(x), Some(y)) = (layer.position_x, layer.position_y) {
        element = element.position(point(px(context.points(x)), px(context.points(y))));
    }
    element = match layer.fit.as_str() {
        "snap_to_window" => element.snap_to_window(),
        "snap_with_margin" => element.snap_to_window_with_margin(px(context.points(layer.margin))),
        _ => element,
    };
    for child in layer.children {
        element = element.child(child.render(context));
    }
    deferred(element)
        .with_priority(layer.priority as usize)
        .into_any_element()
}

#[cfg(feature = "real-gpui")]
pub(crate) fn install_focus_observers(
    focus_handle: gpui::FocusHandle,
    id: String,
    runtime: SharedRuntime,
    window_id: u64,
    window: &mut gpui::Window,
    cx: &mut gpui::App,
) {
    let runtime_for_focus = runtime.clone();
    let id_for_focus = id.clone();
    window
        .on_focus_in(&focus_handle, cx, move |_window, _cx| {
            // The control was made anew and took over its predecessor's focus.
            let refocused = runtime_for_focus
                .refocusing
                .lock()
                .is_ok_and(|mut refocusing| refocusing.remove(&(window_id, id_for_focus.clone())));
            if refocused {
                return;
            }
            let event = runtime_for_focus
                .focus_bindings
                .lock()
                .ok()
                .and_then(|bindings| bindings.get(&(window_id, id_for_focus.clone())).cloned())
                .and_then(|(event, _blur)| event);
            if let Some(event) = event {
                let _ = push_event(
                    &runtime_for_focus,
                    NativeEvent::Focus {
                        kind: InputKind::Focus,
                        window_id,
                        event,
                        id: id_for_focus.clone(),
                    },
                );
            }
        })
        .detach();
    let runtime_for_blur = runtime.clone();
    let id_for_blur = id;
    window
        .on_focus_out(&focus_handle, cx, move |event, window, _cx| {
            // The control was made anew (`refocusing`): its focus went to its new self.
            let handed_over = runtime_for_blur
                .focus_handles
                .lock()
                .ok()
                .and_then(|handles| handles.get(&(window_id, id_for_blur.clone())).cloned())
                .is_some_and(|current| current != event.blurred && current.is_focused(window));
            if handed_over {
                return;
            }
            let event = runtime_for_blur
                .focus_bindings
                .lock()
                .ok()
                .and_then(|bindings| bindings.get(&(window_id, id_for_blur.clone())).cloned())
                .and_then(|(_focus, event)| event);
            if let Some(event) = event {
                let _ = push_event(
                    &runtime_for_blur,
                    NativeEvent::Focus {
                        kind: InputKind::Blur,
                        window_id,
                        event,
                        id: id_for_blur.clone(),
                    },
                );
            }
        })
        .detach();
}

#[cfg(feature = "real-gpui")]
fn request_native_focus(
    focus_handle: &gpui::FocusHandle,
    id: String,
    focus_request: u64,
    runtime: SharedRuntime,
    window_id: u64,
    context: &mut ElementRenderContext<'_, '_>,
) {
    let request = runtime
        .focus_requests
        .lock()
        .map(|mut requests| {
            let previous = requests.insert((window_id, id), focus_request).unwrap_or(0);
            focus_request > 0 && focus_request != previous
        })
        .unwrap_or(false);
    if request {
        focus_after_frame(focus_handle.clone(), context.window, context.cx);
    }
}

/// Focuses `handle` once the frame's other deferred work has run. A dialog or menu
/// closing in the same render returns focus to where it opened from (in a deferral of
/// its own); an element that asked for focus in that render must keep it.
#[cfg(feature = "real-gpui")]
pub(crate) fn focus_after_frame(
    handle: gpui::FocusHandle,
    window: &mut gpui::Window,
    cx: &mut gpui::App,
) {
    window.defer(cx, move |window, cx| {
        window.defer(cx, move |window, cx| handle.focus(window, cx));
    });
}

#[cfg(feature = "real-gpui")]
pub(crate) fn apply_focus_contract(
    mut element: gpui::Div,
    id: String,
    focus_request: u64,
    focus_event: Option<String>,
    blur_event: Option<String>,
    tab_stop: bool,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::Div {
    use gpui::InteractiveElement;

    let focus_handle = context
        .runtime
        .focus_handles
        .lock()
        .ok()
        .map(|mut handles| {
            handles
                .entry((context.window_id, id.clone()))
                .or_insert_with(|| context.cx.focus_handle())
                .clone()
        })
        .unwrap_or_else(|| context.cx.focus_handle());
    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    if let Ok(mut bindings) = runtime.focus_bindings.lock() {
        bindings.insert((window_id, id.clone()), (focus_event, blur_event));
    }
    let install = runtime
        .focus_observers
        .lock()
        .map(|mut observers| observers.insert((window_id, id.clone())))
        .unwrap_or(false);
    if install {
        install_focus_observers(
            focus_handle.clone(),
            id.clone(),
            runtime.clone(),
            window_id,
            context.window,
            context.cx,
        );
    }
    request_native_focus(
        &focus_handle,
        id,
        focus_request,
        runtime,
        window_id,
        context,
    );
    element = element.track_focus(&focus_handle.tab_stop(tab_stop));
    element
}

#[cfg(all(feature = "real-gpui", feature = "components"))]
pub(crate) fn register_test_target(
    element: gpui::Stateful<gpui::Div>,
    id: String,
    focus: Option<gpui::FocusHandle>,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::Stateful<gpui::Div> {
    use gpui::{InteractiveElement, StatefulInteractiveElement};

    // The id is the control's accessibility id too (UI Automation's AutomationId, macOS's
    // AXIdentifier): automation finds it by the id the app gave it.
    let element = element
        .debug_selector(|| id.clone())
        .accessibility_id(id.clone());
    if let Some(focus) = focus {
        if let Ok(mut handles) = context.runtime.focus_handles.lock() {
            handles.insert((context.window_id, id), focus.clone());
        }
        element.track_focus(&focus)
    } else {
        element
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_viewport_primitive(
    children: Vec<ElementNode>,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{div, IntoElement, ParentElement, Styled};

    // Fills the area the window gives the content (below a menu bar, if any), not the
    // whole window. Absolute, so it takes nothing from that area's own sizing.
    div()
        .absolute()
        .top_0()
        .left_0()
        .size_full()
        .flex()
        .flex_col()
        .children(children.into_iter().map(|child| child.render(context)))
        .into_any_element()
}

/// A text run; `observer` (layout inspection) is added inside it, so layout is unchanged.
/// `accessible` is the id and text of its accessibility node: a label whose value is the
/// text, as GPUI's own text elements are (AccessKit's adapters name a label by its value).
#[cfg(feature = "real-gpui")]
pub(crate) fn render_text_primitive(
    styled: gpui::Div,
    text: gpui::StyledText,
    observer: Option<gpui::AnyElement>,
    accessible: Option<(String, gpui::SharedString)>,
) -> gpui::AnyElement {
    use gpui::{InteractiveElement, IntoElement, ParentElement, StatefulInteractiveElement};

    let styled = styled.child(text).children(observer);
    match accessible {
        Some((id, value)) => styled
            .id(id)
            .role(gpui::Role::Label)
            .aria_value(value)
            .into_any_element(),
        None => styled.into_any_element(),
    }
}

/// Whether `c` is whitespace Elixir's `String.split/1` splits on: Unicode `White_Space`
/// without the non-breaking spaces (U+00A0, U+2007, U+202F).
#[cfg(feature = "real-gpui")]
fn is_breakable_whitespace(c: char) -> bool {
    c.is_whitespace() && !matches!(c, '\u{00A0}' | '\u{2007}' | '\u{202F}')
}

/// Splits `text` on breakable whitespace and skips empty segments, matching Elixir's
/// `String.split/1` (`String.Break.split/1`).
#[cfg(feature = "real-gpui")]
fn split_breakable_whitespace(text: &str) -> impl Iterator<Item = &str> {
    text.split(is_breakable_whitespace)
        .filter(|word| !word.is_empty())
}

/// What a text run's accessibility node reads: its text with runs of breakable whitespace
/// as one space (matching `content_text` and Elixir's `String.split/1`, so non-breaking
/// spaces stay intact); `None` for a blank run and for one whose text `said`, the name of
/// the node around it, already says. A run that needs no tidying shares its text rather
/// than copying it.
#[cfg(feature = "real-gpui")]
fn accessible_text(text: &gpui::SharedString, said: Option<&str>) -> Option<gpui::SharedString> {
    let (mut words, mut bytes) = (0, 0);
    for word in split_breakable_whitespace(text) {
        words += 1;
        bytes += word.len();
    }
    if words == 0 {
        return None;
    }
    let tidy = bytes + words - 1 == text.len()
        && !text.contains(|c: char| is_breakable_whitespace(c) && c != ' ');
    let value = if tidy {
        text.clone()
    } else {
        split_breakable_whitespace(text)
            .collect::<Vec<_>>()
            .join(" ")
            .into()
    };
    (!said.is_some_and(|said| said.contains(value.as_ref()))).then_some(value)
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_image_primitive(
    image: ImageData,
    style: StyleAttrs,
    label: Option<String>,
    element_id: String,
    context: &mut ElementRenderContext<'_, '_>,
    observer: Option<gpui::AnyElement>,
) -> gpui::AnyElement {
    use gpui::{
        div, img, InteractiveElement, IntoElement, ObjectFit, ParentElement, Role,
        StatefulInteractiveElement, Styled, StyledImage,
    };

    let (runtime, window_id) = (&context.runtime, context.window_id);

    // A sized image element scales its raster to fit; an unsized one keeps the
    // raster's own dimensions (at the display's UI scale, like any template length).
    // gpui's img lays itself out at the raster's aspect
    // ratio, so given the element's size (or 100% of it) a raster of another shape
    // spilled out of the element. With both sides in points, the image gets the
    // largest size of its own shape that fits, centred in the element. (Pinning
    // the img's aspect ratio to the element's instead stopped the element's
    // ancestors from starting item drags.)
    let (width, height) = (style.width, style.height);
    let ui_scale = runtime.ui_scale();
    let fit_sized = move |image: gpui::Img, size: gpui::Size<gpui::DevicePixels>| match (
        points(width),
        points(height),
    ) {
        (Some(w), Some(h)) if size.width.0 > 0 && size.height.0 > 0 => {
            let (iw, ih) = (size.width.0 as f32, size.height.0 as f32);
            let scale = (w / iw).min(h / ih);
            image.w(gpui::px(iw * scale)).h(gpui::px(ih * scale))
        }
        _ if width.is_some() || height.is_some() => {
            image.size_full().object_fit(ObjectFit::Contain)
        }
        _ if ui_scale != 1.0 && size.width.0 > 0 && size.height.0 > 0 => image
            .w(gpui::px(size.width.0 as f32 * ui_scale))
            .h(gpui::px(size.height.0 as f32 * ui_scale)),
        _ => image,
    };
    // `rounded-*` rounds the picture itself, also when it's letterboxed inside the element.
    let radius = style.border_radius;
    let fit = move |image: gpui::Img, size: gpui::Size<gpui::DevicePixels>| {
        let image = match radius {
            Some(radius) => image.rounded(gpui::px(radius)),
            None => image,
        };
        fit_sized(image, size)
    };

    let image = match image {
        ImageData::Raster(raster) => {
            let render_image = raster.into_render_image();
            let size = render_image.size(0);
            fit(img(render_image), size).into_any_element()
        }
        ImageData::Ref(resource_id) => {
            // A stream's latest frame; before its first, an installed resource of the same
            // id (a still), else nothing: also before the stream opens or after it closes,
            // so a view may show a stream's picture before the stream exists.
            let streamed = crate::stream::frame_for_window(
                runtime,
                &resource_id,
                window_id,
                context.window,
                context.cx,
            );
            let streaming = streamed.is_some();
            if let Some(render_image) = streamed.flatten().or_else(|| {
                runtime
                    .resources
                    .lock()
                    .ok()
                    .and_then(|resources| resources.get(&resource_id).cloned())
            }) {
                let size = render_image.size(0);
                fit(img(render_image), size).into_any_element()
            } else {
                if !streaming {
                    let _ = push_event(
                        runtime,
                        NativeEvent::MissingResource {
                            window_id,
                            id: resource_id,
                        },
                    );
                }
                div().into_any_element()
            }
        }
    };

    let centred = points(width).is_some() && points(height).is_some();

    let mut element = apply_generated_render_styles(div(), style);
    if centred {
        element = element.flex().items_center().justify_center();
    }
    let mut element = element.child(image).children(observer).id(element_id);
    if let Some(label) = label {
        element = element.role(Role::Image).aria_label(label);
    }
    element.into_any_element()
}

#[cfg(feature = "real-gpui")]
fn points(length: Option<gpui::DefiniteLength>) -> Option<f32> {
    match length {
        Some(gpui::DefiniteLength::Absolute(gpui::AbsoluteLength::Pixels(p))) => Some(f32::from(p)),
        _ => None,
    }
}

#[cfg(feature = "real-gpui")]
fn write_accessibility_info(
    node: &mut gpui::accesskit::Node,
    accessibility: &AccessibilitySemantics,
) {
    if let Some(label) = &accessibility.label {
        node.set_label(label.clone());
    }
    if let Some(description) = &accessibility.description {
        node.set_description(description.clone());
    }
    if let Some(value) = &accessibility.value {
        node.set_value(value.clone());
    }
    if let Some(selected) = accessibility.selected {
        node.set_selected(selected);
    }
    if let Some(expanded) = accessibility.expanded {
        node.set_expanded(expanded);
    }
    if let Some(checked) = &accessibility.checked {
        node.set_toggled(checked.toggled());
    }
    if let Some(orientation) = &accessibility.orientation {
        node.set_orientation(orientation.gpui_orientation());
    }
    if accessibility.disabled {
        node.set_disabled();
    }
    if let Some(live) = &accessibility.live {
        node.set_live(live.gpui_live());
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn apply_accessibility_semantics(
    mut element: gpui::Stateful<gpui::Div>,
    accessibility: AccessibilitySemantics,
) -> gpui::Stateful<gpui::Div> {
    use gpui::StatefulInteractiveElement;

    if let Some(role) = accessibility.role {
        element = element.role(role.gpui_role());
    }
    // A live region is announced by its name on Windows and Linux and by its value on
    // macOS (AccessKit's NSAccessibility adapter): without a value of its own, its name is.
    let mut accessibility = accessibility;
    if accessibility.live.is_some() && accessibility.value.is_none() {
        accessibility.value = accessibility.label.clone();
    }
    if let Some(label) = accessibility.label {
        element = element.aria_label(label);
    }
    if let Some(description) = accessibility.description {
        element = element.aria_description(description);
    }
    if let Some(value) = accessibility.value {
        element = element.aria_value(value);
    }
    if let Some(selected) = accessibility.selected {
        element = element.aria_selected(selected);
    }
    if let Some(expanded) = accessibility.expanded {
        element = element.aria_expanded(expanded);
    }
    if let Some(checked) = accessibility.checked {
        element = element.aria_toggled(checked.toggled());
    }
    if let Some(orientation) = accessibility.orientation {
        element = element.aria_orientation(orientation.gpui_orientation());
    }
    // GPUI has no builders for these: they go straight onto the element's AccessKit node.
    // A live region (AccessKit `live`) is announced by screen readers when its name changes.
    let disabled = accessibility.disabled;
    let live = accessibility.live.map(|live| live.gpui_live());
    if disabled || live.is_some() {
        element = element.a11y_synthetic_children(move |builder| {
            let node = builder.parent_node();
            if disabled {
                node.set_disabled();
            }
            if let Some(live) = live {
                node.set_live(live);
            }
        });
    }
    element
}

/// A tag's default look (a `<button>`'s padding, rounding and pointing hand), applied
/// before the element's own styles so the template's classes win.
#[cfg(feature = "real-gpui")]
pub(crate) fn apply_container_semantics(element: gpui::Div, tag: GeneratedElementTag) -> gpui::Div {
    use gpui::Styled;

    match tag {
        GeneratedElementTag::Button => element
            .cursor(gpui::CursorStyle::PointingHand)
            .rounded(gpui::px(6.0))
            .px(gpui::px(10.0))
            .py(gpui::px(6.0)),
        GeneratedElementTag::Scroll => element,
        GeneratedElementTag::List | GeneratedElementTag::Item | GeneratedElementTag::Span => {
            element
        }
        _ => element,
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_text_surface_primitive(
    element_id: usize,
    surface: TextSurfaceNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    component::text_surface::render(element_id, surface, context)
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_input_primitive(
    element_id: usize,
    input_node: InputNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{div, AppContext, InteractiveElement, ParentElement};

    let InputNode {
        style,
        id: stable_id,
        value,
        placeholder,
        focus_request,
        change,
        keydown,
        keyup,
        focus,
        blur,
    } = input_node;
    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    // An input with an id is keyed by it, as `UI.input` is: element numbers shift when the
    // tree above changes (a banner, an error line), which would replace the input and drop
    // its focus, selection and pending edits.
    let input_id = match &stable_id {
        Some(id) => format!(
            "gpui-elixir-input-{window_id}-{}-id-{id}",
            context.id_namespace
        ),
        None => format!(
            "gpui-elixir-input-{window_id}-{}-{element_id}",
            context.id_namespace
        ),
    };
    let focus_enabled = focus_request > 0 || focus.is_some() || blur.is_some();
    let public_id = stable_id.unwrap_or_else(|| input_id.clone());
    if focus_enabled {
        if let Ok(mut bindings) = runtime.focus_bindings.lock() {
            bindings.insert(
                (window_id, public_id.clone()),
                (focus.clone(), blur.clone()),
            );
        }
    }
    context.active_input_ids.insert(input_id.clone());
    let input = if let Some(input) = context.input_entities.get(&input_id).cloned() {
        context.cx.update_entity(&input, |input, _cx| {
            input.update_props(value.clone(), placeholder.clone(), change.clone());
        });
        input
    } else {
        let input = context.cx.new(|cx| {
            NativeTextInput::new(
                input_id.clone(),
                runtime.clone(),
                window_id,
                value.clone(),
                placeholder.clone(),
                change.clone(),
                cx,
            )
        });
        context
            .input_entities
            .insert(input_id.clone(), input.clone());
        input
    };

    let focus_handle = input.read(context.cx).native_focus_handle();
    // Registered under its id, as focusable containers are, so the inspector can focus it.
    if let Ok(mut handles) = runtime.focus_handles.lock() {
        handles.insert((window_id, public_id.clone()), focus_handle.clone());
    }
    if let Ok(mut fields) = runtime.text_fields.lock() {
        fields.insert((window_id, public_id.clone()), input_id.clone());
    }
    let observer = runtime.inspector.enabled().then(|| {
        crate::inspect::element_observer(
            crate::inspect::InspectMeta {
                id: Some(public_id.clone()),
                index: element_id as u32,
                tag: "input".to_string(),
                features: vec!["focus".to_string()],
                role: Some("textbox".to_string()),
                label: placeholder.clone(),
                text: None,
                focus: Some(focus_handle.clone()),
                value_key: Some(input_id.clone()),
                value: None,
                owner: None,
                background: None,
                drawn: None,
                pan_zoom: None,
                scroll: None,
            },
            runtime.clone(),
            window_id,
        )
    });
    let install = if focus_enabled {
        runtime
            .focus_observers
            .lock()
            .map(|mut observers| observers.insert((window_id, public_id.clone())))
            .unwrap_or(false)
    } else {
        false
    };
    if install {
        install_focus_observers(
            focus_handle.clone(),
            public_id.clone(),
            runtime.clone(),
            window_id,
            context.window,
            context.cx,
        );
    }
    if focus_enabled {
        request_native_focus(
            &focus_handle,
            public_id.clone(),
            focus_request,
            runtime.clone(),
            window_id,
            context,
        );
    }

    let element = apply_generated_render_styles(div(), style)
        .debug_selector(move || public_id)
        .child(input)
        .children(observer);
    apply_input_events(element, input_id, keydown, keyup, runtime, window_id)
}

#[cfg(feature = "real-gpui")]
pub(crate) struct ContainerMotion {
    stable_id: String,
    request: u64,
    duration_ms: u64,
    delay_ms: u64,
    easing: String,
    enabled: bool,
    from_opacity: f64,
    from_x: f64,
    from_y: f64,
}

impl<E: gpui::IntoElement + 'static> gpui::IntoElement for MotionElement<E> {
    type Element = Self;

    fn into_element(self) -> Self::Element {
        self
    }
}

impl<E: gpui::IntoElement + 'static> gpui::Element for MotionElement<E> {
    type RequestLayoutState = <gpui::AnimationElement<E> as gpui::Element>::RequestLayoutState;
    type PrepaintState = <gpui::AnimationElement<E> as gpui::Element>::PrepaintState;

    fn id(&self) -> Option<gpui::ElementId> {
        gpui::Element::id(&self.animation)
    }

    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        gpui::Element::source_location(&self.animation)
    }

    fn a11y_role(&self) -> Option<gpui::Role> {
        self.accessibility
            .role
            .as_ref()
            .map(AccessibilityRole::gpui_role)
    }

    fn write_a11y_info(&self, node: &mut gpui::accesskit::Node) {
        write_accessibility_info(node, &self.accessibility);
        for action in &self.actions {
            node.add_action(*action);
        }
    }

    fn request_layout(
        &mut self,
        id: Option<&gpui::GlobalElementId>,
        inspector_id: Option<&gpui::InspectorElementId>,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> (gpui::LayoutId, Self::RequestLayoutState) {
        self.animation.request_layout(id, inspector_id, window, cx)
    }

    fn prepaint(
        &mut self,
        id: Option<&gpui::GlobalElementId>,
        inspector_id: Option<&gpui::InspectorElementId>,
        bounds: gpui::Bounds<gpui::Pixels>,
        state: &mut Self::RequestLayoutState,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> Self::PrepaintState {
        self.animation
            .prepaint(id, inspector_id, bounds, state, window, cx)
    }

    fn paint(
        &mut self,
        id: Option<&gpui::GlobalElementId>,
        inspector_id: Option<&gpui::InspectorElementId>,
        bounds: gpui::Bounds<gpui::Pixels>,
        request_layout: &mut Self::RequestLayoutState,
        prepaint: &mut Self::PrepaintState,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) {
        self.animation.paint(
            id,
            inspector_id,
            bounds,
            request_layout,
            prepaint,
            window,
            cx,
        );
    }
}

#[cfg(feature = "real-gpui")]
struct MotionElement<E> {
    animation: gpui::AnimationElement<E>,
    accessibility: AccessibilitySemantics,
    actions: Vec<gpui::AccessibleAction>,
}

#[cfg(feature = "real-gpui")]
fn apply_container_motion(
    element: gpui::Stateful<gpui::Div>,
    motion: ContainerMotion,
    accessibility: AccessibilitySemantics,
    actions: Vec<gpui::AccessibleAction>,
) -> gpui::AnyElement {
    use gpui::{Animation, AnimationExt, IntoElement, Styled};
    use std::time::Duration;

    if !motion.enabled {
        return apply_accessibility_semantics(element, accessibility).into_any_element();
    }

    let id = format!("gpui-motion-{}-{}", motion.stable_id, motion.request);
    let duration_ms = motion.duration_ms.max(1);
    let total_ms = duration_ms.saturating_add(motion.delay_ms);
    let easing = motion.easing;
    let delay_ms = motion.delay_ms;
    let animation = Animation::new(Duration::from_millis(total_ms)).with_easing(move |delta| {
        let elapsed_ms = delta * total_ms as f32;
        let progress = ((elapsed_ms - delay_ms as f32) / duration_ms as f32).clamp(0.0, 1.0);
        motion_easing(&easing, progress)
    });
    let from_opacity = motion.from_opacity;
    let from_x = motion.from_x;
    let from_y = motion.from_y;

    MotionElement {
        animation: element
            .relative()
            .with_animation(id, animation, move |element, delta| {
                element
                    .opacity(lerp(from_opacity as f32, 1.0, delta))
                    .left(gpui::px(lerp(from_x as f32, 0.0, delta)))
                    .top(gpui::px(lerp(from_y as f32, 0.0, delta)))
            }),
        accessibility,
        actions,
    }
    .into_any_element()
}

#[cfg(feature = "real-gpui")]
fn motion_easing(easing: &str, delta: f32) -> f32 {
    gpui_core::render::motion_easing(easing, delta)
}

#[cfg(feature = "real-gpui")]
fn lerp(from: f32, to: f32, delta: f32) -> f32 {
    gpui_core::render::lerp(from, to, delta)
}

#[cfg(all(test, feature = "real-gpui"))]
mod motion_tests {
    use super::{lerp, motion_easing};

    #[test]
    fn easing_presets_are_bounded_and_reach_endpoints() {
        for easing in ["linear", "ease_in", "ease_out", "ease_in_out"] {
            assert_eq!(motion_easing(easing, 0.0), 0.0);
            assert_eq!(motion_easing(easing, 1.0), 1.0);
            assert!((0.0..=1.0).contains(&motion_easing(easing, 0.5)));
        }
    }

    #[test]
    fn interpolation_reaches_declared_endpoints() {
        assert_eq!(lerp(-12.0, 0.0, 0.0), -12.0);
        assert_eq!(lerp(-12.0, 0.0, 1.0), 0.0);
        assert_eq!(lerp(0.25, 1.0, 0.5), 0.625);
    }
}

#[cfg(all(test, feature = "real-gpui"))]
mod accessibility_tests {
    use super::{accessible_text, write_accessibility_info};
    use crate::gpui::accesskit::{Live, Node, Role};
    use crate::gpui::SharedString;
    use crate::{AccessibilityLive, AccessibilityRole, AccessibilitySemantics};

    #[test]
    fn a_live_region_reports_its_politeness_and_name() {
        let mut node = Node::new(Role::Status);
        write_accessibility_info(
            &mut node,
            &AccessibilitySemantics {
                role: Some(AccessibilityRole::Status),
                label: Some("Saved to Documents".to_string()),
                live: Some(AccessibilityLive::Polite),
                ..Default::default()
            },
        );
        assert_eq!(node.live(), Some(Live::Polite));
        assert_eq!(node.label(), Some("Saved to Documents"));

        let mut urgent = Node::new(Role::Status);
        write_accessibility_info(
            &mut urgent,
            &AccessibilitySemantics {
                live: Some(AccessibilityLive::Assertive),
                ..Default::default()
            },
        );
        assert_eq!(urgent.live(), Some(Live::Assertive));

        let mut quiet = Node::new(Role::Group);
        write_accessibility_info(&mut quiet, &AccessibilitySemantics::default());
        assert_eq!(quiet.live(), None);
    }

    #[test]
    fn a_text_run_reads_its_text_with_whitespace_collapsed() {
        let tidy = SharedString::from("Saved to Documents at 10:42".to_string());
        let value = accessible_text(&tidy, None).expect("a text run has a node");
        assert_eq!(value.as_ref(), "Saved to Documents at 10:42");
        // Already tidy: the node shares the run's text, no copy (a text this long is on
        // the heap; a short one is kept inline and copied with its handle).
        assert!(std::ptr::eq(value.as_ptr(), tidy.as_ptr()));

        let untidy = SharedString::from("  Display name\n  (required) ".to_string());
        assert_eq!(
            accessible_text(&untidy, None).as_deref(),
            Some("Display name (required)")
        );
        let tab = SharedString::from("Name:\tAda".to_string());
        assert_eq!(accessible_text(&tab, None).as_deref(), Some("Name: Ada"));

        for blank in ["", "   ", "\n\t"] {
            assert_eq!(accessible_text(&SharedString::from(blank), None), None);
        }
    }

    #[test]
    fn non_breaking_whitespace_is_preserved_like_elixir_string_split() {
        // Non-breaking spaces stay intact inside text (both tidy and untidy runs) and
        // match Elixir's String.split/1.
        let nbsp =
            SharedString::from("Total balance:\u{00A0}10\u{00A0}000\u{2007}!\u{202F}?".to_string());
        let value = accessible_text(&nbsp, None).expect("NBSP text has a node");
        assert_eq!(
            value.as_ref(),
            "Total balance:\u{00A0}10\u{00A0}000\u{2007}!\u{202F}?"
        );
        // Already tidy: the node shares the run's text, no copy (long enough to be on
        // the heap).
        assert!(std::ptr::eq(value.as_ptr(), nbsp.as_ptr()));

        let untidy_nbsp = SharedString::from("  10\u{00A0}000\n  20\u{202F}000\t30\u{2007}000 ");
        assert_eq!(
            accessible_text(&untidy_nbsp, None).as_deref(),
            Some("10\u{00A0}000 20\u{202F}000 30\u{2007}000")
        );

        // Runs made only of non-breaking spaces are kept, not dropped as blank.
        for nb_only in [
            "\u{00A0}",
            "\u{2007}",
            "\u{202F}",
            "\u{00A0}\u{2007}\u{202F}",
        ] {
            assert_eq!(
                accessible_text(&SharedString::from(nb_only), None).as_deref(),
                Some(nb_only)
            );
        }
        assert_eq!(
            accessible_text(&SharedString::from(" \u{00A0} "), None).as_deref(),
            Some("\u{00A0}")
        );

        // `content_text` preserves non-breaking spaces too, so derived names and `said`
        // agree with `accessible_text`.
        let children = vec![crate::ElementNode::Text(crate::TextNode {
            style: crate::StyleAttrs::default(),
            text: "  10\u{00A0}000\nitems ".to_string(),
        })];
        let name = super::content_text(&children);
        assert_eq!(name, "10\u{00A0}000 items");
        assert_eq!(
            accessible_text(&SharedString::from("10\u{00A0}000"), Some(&name)),
            None
        );
    }

    #[test]
    fn a_text_run_the_node_around_it_says_gets_no_node_of_its_own() {
        let save = SharedString::from("Save");
        // A button named "Save as PDF" says "Save"; a heading "Invoice March" says both
        // of its runs.
        assert_eq!(accessible_text(&save, Some("Save as PDF")), None);
        assert_eq!(
            accessible_text(&SharedString::from(" March "), Some("Invoice March")),
            None
        );
        // A name that doesn't say it, or a node without a name, leaves it its own node.
        assert_eq!(
            accessible_text(&save, Some("Close")).as_deref(),
            Some("Save")
        );
        assert_eq!(accessible_text(&save, Some("")).as_deref(), Some("Save"));
    }
}

/// Text runs as a screen reader gets them, rendered by the view into a test window with
/// a simulated screen reader connected (a debug build: GPUI's duplicate-node check
/// panics on two nodes with one id).
#[cfg(all(test, feature = "real-gpui"))]
mod text_node_tests {
    use crate::gpui;
    use crate::gpui::accesskit::{NodeId, Role, TreeUpdate};
    use crate::{AccessibilityRole, ContainerNode, ElementNode, StyleAttrs, TextNode};

    fn text(text: &str) -> ElementNode {
        ElementNode::Text(TextNode {
            text: text.to_string(),
            style: StyleAttrs::default(),
        })
    }

    fn div(children: Vec<ElementNode>) -> ElementNode {
        ElementNode::Div(ContainerNode::plain_div(StyleAttrs::default(), children))
    }

    fn with_role(id: &str, role: AccessibilityRole, children: Vec<ElementNode>) -> ElementNode {
        let mut node = ContainerNode::plain_div(StyleAttrs::default(), children);
        node.id = Some(id.to_string());
        node.accessibility.role = Some(role);
        ElementNode::Div(node)
    }

    /// A heading and a status named by their text, a text run, and rows of the same
    /// `action` text.
    fn tree(action: &str) -> ElementNode {
        let mut children = vec![
            with_role(
                "title",
                AccessibilityRole::Heading,
                vec![text("Invoice "), div(vec![text("March")])],
            ),
            with_role("status", AccessibilityRole::Status, vec![text("Saved")]),
            text("Profile"),
        ];
        children.extend((1..=12).map(|row| div(vec![text(&format!("Row {row}")), text(action)])));
        div(children)
    }

    /// The text nodes in tree order: id and text.
    fn labels(update: &TreeUpdate) -> Vec<(NodeId, String)> {
        update
            .nodes
            .iter()
            .filter(|(_id, node)| node.role() == Role::Label)
            .map(|(id, node)| (*id, node.value().unwrap_or_default().to_string()))
            .collect()
    }

    #[gpui::test]
    fn text_runs_are_labels_whose_ids_stay_across_renders(cx: &mut gpui::TestAppContext) {
        let runtime = std::sync::Arc::new(crate::runtime::RuntimeState::new());
        let state = std::sync::Arc::new(crate::WindowState::new(tree("Delete"), Vec::new()));
        let state_for_view = state.clone();
        let (_view, cx) = cx.add_window_view(move |_window, _cx| {
            crate::ElixirRoot::new(state_for_view, runtime, 7, false, false, false)
        });
        assert!(cx.simulate_a11y_activation());
        cx.update(|window, _cx| window.refresh());
        cx.run_until_parked();

        let update = cx
            .a11y_tree()
            .expect("a frame with a screen reader connected");
        let first = labels(&update);
        let texts: Vec<&str> = first.iter().map(|(_id, text)| text.as_str()).collect();
        let mut expected = vec!["Profile".to_string()];
        for row in 1..=12 {
            expected.extend([format!("Row {row}"), "Delete".to_string()]);
        }
        // The heading's and the status's text is their name, not nodes of its own.
        assert_eq!(texts, expected);
        for role in [Role::Heading, Role::Status] {
            let (_id, node) = update
                .nodes
                .iter()
                .find(|(_id, node)| node.role() == role)
                .expect("the named node");
            assert!(node.children().is_empty(), "{role:?} holds no text nodes");
        }
        assert_eq!(
            update
                .nodes
                .iter()
                .find(|(_id, node)| node.role() == Role::Heading)
                .and_then(|(_id, node)| node.label()),
            Some("Invoice March")
        );

        // Another text in the same places: the same nodes, with the new text.
        state.replace_tree(tree("Remove"), 0);
        cx.update(|window, _cx| window.refresh());
        cx.run_until_parked();
        let second = labels(&cx.a11y_tree().expect("the next frame"));
        let ids =
            |labels: &[(NodeId, String)]| labels.iter().map(|(id, _)| *id).collect::<Vec<_>>();
        assert_eq!(ids(&second), ids(&first));
        assert_eq!(
            second.iter().filter(|(_id, text)| text == "Remove").count(),
            12
        );
    }
}

#[cfg(feature = "real-gpui")]
// Windows handles window controls by hit-testing (`WindowControlArea`), not listeners.
#[cfg_attr(target_os = "windows", allow(unused_variables, unused_imports))]
pub(crate) fn apply_window_control(
    mut element: gpui::Stateful<gpui::Div>,
    control: Option<String>,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::Stateful<gpui::Div> {
    use gpui::{InteractiveElement, MouseButton, StatefulInteractiveElement, WindowControlArea};

    match control.as_deref() {
        Some("drag") => {
            element = element.window_control_area(WindowControlArea::Drag);
            #[cfg(not(target_os = "windows"))]
            {
                element = element.on_mouse_down(MouseButton::Left, move |event, window, _cx| {
                    if event.click_count == 2 {
                        #[cfg(target_os = "macos")]
                        window.titlebar_double_click();
                        #[cfg(not(target_os = "macos"))]
                        window.zoom_window();
                    } else {
                        window.start_window_move();
                    }
                });
            }
        }
        Some("close") => {
            element = element.window_control_area(WindowControlArea::Close);
            #[cfg(not(target_os = "windows"))]
            {
                element = element.on_click(move |_event, _window, _cx| {
                    let _ = push_event(&runtime, NativeEvent::WindowCloseRequest { window_id });
                });
            }
        }
        Some("maximize") => {
            element = element.window_control_area(WindowControlArea::Max);
            #[cfg(not(target_os = "windows"))]
            {
                element = element.on_click(|_event, window, _cx| window.zoom_window());
            }
        }
        Some("minimize") => {
            element = element.window_control_area(WindowControlArea::Min);
            #[cfg(not(target_os = "windows"))]
            {
                element = element.on_click(|_event, window, _cx| window.minimize_window());
            }
        }
        _ => {}
    }

    element
}

/// Roles whose accessible name comes from the text inside them when they have no label.
#[cfg(feature = "real-gpui")]
fn named_by_content(role: &AccessibilityRole) -> bool {
    matches!(
        role,
        AccessibilityRole::Button
            | AccessibilityRole::Link
            | AccessibilityRole::Tab
            | AccessibilityRole::Checkbox
            | AccessibilityRole::Radio
            | AccessibilityRole::Switch
            | AccessibilityRole::Heading
            | AccessibilityRole::ListItem
            | AccessibilityRole::TreeItem
            | AccessibilityRole::Dialog
            | AccessibilityRole::Status
    )
}

/// The text runs inside `children`, in order, with runs of breakable whitespace as one
/// space (matching `accessible_text` and Elixir's `String.split/1`). Text that isn't
/// displayed (`display: none`, itself or a container around it) says nothing.
#[cfg(feature = "real-gpui")]
pub(crate) fn content_text(children: &[ElementNode]) -> String {
    fn displayed(style: &StyleAttrs) -> bool {
        style.display.as_deref() != Some("none")
    }
    fn collect<'a>(children: &'a [ElementNode], texts: &mut Vec<&'a str>) {
        for child in children {
            match child {
                ElementNode::Text(node) if displayed(&node.style) => texts.push(&node.text),
                ElementNode::Div(node) if displayed(&node.style) => collect(&node.children, texts),
                _ => {}
            }
        }
    }
    let mut texts = Vec::new();
    collect(children, &mut texts);
    texts
        .iter()
        .flat_map(|text| split_breakable_whitespace(text))
        .collect::<Vec<_>>()
        .join(" ")
}

#[cfg(feature = "real-gpui")]
pub(crate) fn render_container_primitive(
    element_id: usize,
    node: ContainerNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{div, InteractiveElement, ParentElement, StatefulInteractiveElement};

    let ContainerNode {
        tag,
        style,
        id: stable_id,
        accessibility,
        children,
        click,
        bounds_change,
        focus_request,
        focus,
        blur,
        motion_request,
        motion_duration,
        motion_delay,
        motion_easing,
        motion_policy,
        motion_from_opacity,
        motion_from_x,
        motion_from_y,
        window_control,
        drag_id,
        drag_label,
        drag_image,
        drop_axis,
        item_drag_start,
        item_drag_end,
        item_drag_over,
        item_drop,
        pointer,
        title,
        scroll: scroll_event,
        scrollbar,
        scroll_request,
        scroll_top,
        scroll_to,
    } = node;
    let runtime = context.runtime.clone();
    let window_id = context.window_id;
    // A scroll container's state (`scroll`): the offset it keeps and the view asks for.
    let scroll_id = (tag == GeneratedElementTag::Scroll).then(|| {
        stable_id.clone().unwrap_or_else(|| {
            format!(
                "gpui-elixir-scroll-{window_id}-{}-{element_id}",
                context.id_namespace
            )
        })
    });
    let scroll_state = scroll_id.as_ref().map(|id| {
        let state = scroll::state(id, context.window);
        let top = context.points(scroll_top.unwrap_or(0.0));
        scroll::apply_request(&state, scroll_request, top, scroll_to);
        state
    });
    let scroll_handle = scroll_state
        .as_ref()
        .map(|state| state.borrow().handle.clone());
    let gutter = scroll_state.as_ref().map_or(0.0, |state| {
        scroll::gutter(state, scrollbar, runtime.ui_scale())
    });
    // State styles are interactivity rather than style: applied below (`state_style`).
    let mut style = style;
    let group = style.group.take();
    let states = style.states.take().unwrap_or_default();
    // The tag's defaults first, so the template's own classes (padding, rounding, cursor)
    // override them.
    let mut element = apply_generated_render_styles(apply_container_semantics(div(), tag), style);

    // Children added before the real ones (observers), so component children can be found
    // by position in the bounds the container reports for them.
    let inspecting = runtime.inspector.enabled();
    let background = if inspecting {
        use gpui::Styled;
        crate::inspect::background_of(element.style().background.as_ref())
    } else {
        None
    };

    let mut accessibility = accessibility;
    // A `<button>` is a button unless the template gives it another role (a radio of a
    // segmented control).
    if tag == GeneratedElementTag::Button && accessibility.role.is_none() {
        accessibility.role = Some(AccessibilityRole::Button);
    }
    // A button, link, heading… without a label is named by the text inside it, as screen
    // readers expect (and the inspector reads it): the name goes on the element, and the
    // text runs it says get no nodes of their own (`said`, below).
    if accessibility.label.is_none() && accessibility.role.as_ref().is_some_and(named_by_content) {
        let text = content_text(&children);
        if !text.is_empty() {
            accessibility.label = Some(text);
        }
    }
    // A title names an element that has no other name and describes one that has, as a
    // web page's does.
    if let Some(title) = &title {
        if accessibility.label.is_none() {
            accessibility.label = Some(title.clone());
        } else if accessibility.description.is_none() {
            accessibility.description = Some(title.clone());
        }
    }

    // A button, link, radio, switch… that answers clicks is a Tab stop (`apply_click_event`).
    let keyboard_control = click.is_some()
        && !accessibility.disabled
        && accessibility.role.as_ref().is_some_and(|role| {
            role.is_activatable() || matches!(role, AccessibilityRole::ListItem)
        });
    // A focus contract, or a keyboard control with a stable id: its focus handle is
    // registered under its id (below).
    let focus_contract = focus_request > 0
        || focus.is_some()
        || blur.is_some()
        || (keyboard_control && stable_id.is_some());
    // Interaction states, decided by gpui as it paints (hover, focus...), the default focus
    // ring of a keyboard control, and focus-within, decided from the frame just drawn.
    // The inspector reports the states of those with state styles (a keyboard control's
    // focus ring is one) and of groups, which their members' group states follow.
    let probed = keyboard_control || group.is_some() || states != StateStyles::default();
    element = state_style::apply_states(element, group, &states, keyboard_control);
    let mut probe = InteractionProbe::default();
    if let Some(refinement) = &states.focus_within {
        let registered = stable_id.as_ref().filter(|_| focus_contract).map(|id| {
            let fresh = context.cx.focus_handle();
            runtime
                .focus_handles
                .lock()
                .map(|mut handles| {
                    handles
                        .entry((window_id, id.clone()))
                        .or_insert(fresh.clone())
                        .clone()
                })
                .unwrap_or(fresh)
        });
        let key = stable_id
            .clone()
            .unwrap_or_else(|| format!("{}-{element_id}", context.id_namespace));
        let tracked = registered.is_none();
        let (styled, handle) = state_style::apply_focus_within(
            element,
            refinement,
            registered,
            &key,
            keyboard_control,
            context,
        );
        element = styled;
        probe.focus = tracked.then_some(handle);
    }
    let synthetic_children = usize::from(bounds_change.is_some()) + usize::from(inspecting);

    if let Some(event) = bounds_change {
        use gpui::Styled;

        let id = stable_id
            .clone()
            .expect("bounds-observed containers require stable IDs");
        let runtime_for_bounds = runtime.clone();
        let bounds_handle = scroll_handle.clone();
        let observer = gpui::canvas(
            move |bounds, _window, _cx| {
                // A scroll container's own bounds, not its scrolled content's.
                let bounds = bounds_handle
                    .as_ref()
                    .map_or(bounds, |handle| handle.bounds());
                // In template points, the space the app's lengths are in: what it sizes or
                // places from them is scaled with the display's UI scale like any template
                // length (window points at the default scale of 1).
                let scale = f64::from(runtime_for_bounds.ui_scale());
                let value = crate::event::ElementBoundsGeometry {
                    id: id.clone(),
                    x: f32::from(bounds.origin.x) as f64 / scale,
                    y: f32::from(bounds.origin.y) as f64 / scale,
                    width: f32::from(bounds.size.width) as f64 / scale,
                    height: f32::from(bounds.size.height) as f64 / scale,
                    coordinate_space: crate::ui_scale::APP_COORDINATE_SPACE.to_string(),
                };
                let changed = runtime_for_bounds
                    .element_bounds
                    .lock()
                    .map(|mut known| known.observe(window_id, &value))
                    .unwrap_or(false);
                if changed {
                    let _ = push_event(
                        &runtime_for_bounds,
                        NativeEvent::Bounds {
                            window_id,
                            event: event.clone(),
                            value,
                        },
                    );
                }
            },
            |_bounds, _prepaint, _window, _cx| {},
        )
        .absolute()
        .inset_0();
        element = element.child(observer);
    }

    if inspecting {
        let features = [
            (click.is_some(), "click"),
            (drag_id.is_some(), "drag_source"),
            (
                item_drag_over.is_some() || item_drop.is_some(),
                "drop_target",
            ),
            (pointer.is_some(), "pointer"),
            (
                focus_request > 0 || focus.is_some() || blur.is_some() || keyboard_control,
                "focus",
            ),
            (tag == GeneratedElementTag::Scroll, "scroll"),
        ]
        .into_iter()
        .filter(|(has, _name)| *has)
        .map(|(_has, name)| name.to_string())
        .collect();
        let meta = crate::inspect::InspectMeta {
            id: stable_id.clone(),
            index: element_id as u32,
            tag: format!("{tag:?}").to_lowercase(),
            features,
            role: accessibility
                .role
                .map(|role| format!("{role:?}").to_lowercase()),
            label: accessibility.label.clone(),
            text: None,
            focus: None,
            value_key: None,
            value: None,
            owner: None,
            background,
            drawn: None,
            pan_zoom: None,
            scroll: scroll_handle
                .clone()
                .map(|handle| crate::inspect::InspectScroll::Handle { handle, gutter }),
        };
        element = element.child(if probed {
            crate::inspect::interaction_observer(meta, probe, runtime.clone(), window_id)
        } else {
            crate::inspect::element_observer(meta, runtime.clone(), window_id)
        });
    }

    // Asked to be scrolled into view by the scroll container it is in.
    let revealer = match (&context.scroll_reveal, &stable_id) {
        (Some((reveal, state)), Some(id)) if reveal == id => {
            Some(scroll::revealer(state.clone(), id.clone()))
        }
        _ => None,
    };
    let outer_scroll_reveal = scroll_state.as_ref().map(|state| {
        let reveal = scroll::pending_reveal(state).map(|id| (id, state.clone()));
        std::mem::replace(&mut context.scroll_reveal, reveal)
    });

    // A group's radios are one radio group: render them knowing it.
    let outer_radio_group =
        matches!(accessibility.role, Some(AccessibilityRole::Group)).then(|| {
            let group = radio_group::RadioGroup::of(&children);
            if let Some(group) = &group {
                let key = stable_id
                    .clone()
                    .unwrap_or_else(|| format!("{}-{element_id}", context.id_namespace));
                group.follow_check(key, context);
            }
            std::mem::replace(&mut context.radio_group, group)
        });
    let radio = match (&context.radio_group, &stable_id) {
        (Some(group), Some(id)) if matches!(accessibility.role, Some(AccessibilityRole::Radio)) => {
            group.member(id)
        }
        _ => None,
    };
    // Inside a node, its name speaks for the text runs it says; a role-less wrapper has no
    // node, so the node around it still does.
    let outer_said = (accessibility.role.is_some() && context.window.is_a11y_active())
        .then(|| std::mem::replace(&mut context.said, accessibility.label.clone()));
    let mut component_metas = Vec::new();
    for (position, child) in children.into_iter().enumerate() {
        if inspecting {
            if let Some(meta) = crate::inspect::component_meta(
                &child,
                context.next_element_id,
                context.window_id,
                &context.id_namespace,
            ) {
                component_metas.push((synthetic_children + position, meta));
            }
        }
        element = element.child(child.render(context));
    }
    if let Some(outer) = outer_radio_group {
        context.radio_group = outer;
    }
    if let Some(outer) = outer_said {
        context.said = outer;
    }
    if let Some(outer) = outer_scroll_reveal {
        context.scroll_reveal = outer;
    }
    if let Some(revealer) = revealer {
        element = element.child(revealer);
    }
    if !component_metas.is_empty() {
        element = element.on_children_prepainted(crate::inspect::children_recorder(
            component_metas,
            scroll_handle.clone(),
            runtime.clone(),
            window_id,
        ));
    }

    if let Some(event) = pointer {
        let id = stable_id
            .clone()
            .expect("pointer-watching containers require stable IDs");
        element = element.child(pointer::pointer_observer(
            id,
            event,
            runtime.clone(),
            window_id,
        ));
    }

    if item_drag_over.is_some() || item_drop.is_some() {
        let target_id = stable_id
            .clone()
            .expect("drop-target containers require stable IDs");
        element = item_drag::apply_item_drop_target(
            element,
            item_drag::ItemDropTarget {
                target_id,
                vertical: drop_axis == "vertical",
                over_event: item_drag_over,
                drop_event: item_drop,
            },
            runtime.clone(),
            window_id,
        );
    }

    let item_drag_source = drag_id.map(|drag_id| item_drag::ItemDragSource {
        drag_id,
        label: drag_label,
        image: drag_image,
        start_event: item_drag_start,
        end_event: item_drag_end,
    });

    let ui_scale = f64::from(context.runtime.ui_scale());
    let motion = |stable_id: String| ContainerMotion {
        stable_id,
        request: motion_request,
        duration_ms: motion_duration,
        delay_ms: motion_delay,
        easing: motion_easing,
        enabled: motion_request > 0 && motion_policy != "disabled",
        from_opacity: motion_from_opacity,
        from_x: motion_from_x * ui_scale,
        from_y: motion_from_y * ui_scale,
    };

    // A keyboard control with a stable id has its focus handle registered under that id,
    // as a focus contract's is: the inspector reports and moves its focus, and focus
    // events reach it if asked for.
    if focus_contract {
        let id = stable_id
            .clone()
            .expect("focus-enabled containers require stable IDs");
        // A radio of a group is a Tab stop only if it is the group's stop.
        let tab_stop = radio.as_ref().is_none_or(|radio| radio.tab_stop());
        element = apply_focus_contract(element, id, focus_request, focus, blur, tab_stop, context);
        if let Some(radio) = radio.filter(|_| keyboard_control) {
            element = radio.arrow_keys(element, runtime.clone(), window_id);
        }
    }

    // Last, over the children: the pointer watcher and the tooltip it shows.
    if let Some(title) = title {
        let focus = stable_id.as_ref().and_then(|id| {
            let handles = runtime.focus_handles.lock().ok()?;
            handles.get(&(window_id, id.clone())).cloned()
        });
        let key = stable_id
            .clone()
            .unwrap_or_else(|| format!("{}-{element_id}", context.id_namespace));
        // Recorded past the window's tree positions, so it joins none of its nodes.
        let inspect_index = inspecting.then(|| u32::MAX - element_id as u32);
        element = element.child(tooltip::tooltip_layer(
            key,
            title,
            focus,
            inspect_index,
            context,
        ));
    }

    if let (Some(scroll_id), Some(state)) = (scroll_id, scroll_state) {
        use gpui::Styled;

        let handle = state.borrow().handle.clone();
        // Last, so the scrollbar is drawn over the content.
        let overlay = scroll::overlay(scroll::Overlay {
            state,
            event: scroll_event,
            scrollbar,
            gutter,
            runtime: runtime.clone(),
            window_id,
        });
        let selector = scroll_id.clone();
        let element = element
            .child(overlay)
            .scrollbar_width(gpui::px(gutter))
            .debug_selector(move || selector)
            .id(scroll_id.clone())
            .overflow_y_scroll()
            .track_scroll(&handle);
        let element = state_style::apply_press_states(element, states.press());
        let element = apply_window_control(element, window_control, runtime.clone(), window_id);
        let element = if let Some(event) = click {
            let runtime_for_click = runtime.clone();
            element.on_click(move |click, _window, _cx| {
                let _ = push_event(
                    &runtime_for_click,
                    NativeEvent::Click {
                        window_id,
                        event: event.clone(),
                        modifiers: crate::event::click_modifiers(&click.modifiers()),
                    },
                );
            })
        } else {
            element
        };
        apply_container_motion(element, motion(scroll_id), accessibility, vec![])
    } else {
        let accessibility_id = stable_id.clone();
        let element_id =
            stable_id.unwrap_or_else(|| format!("{}-{element_id}", context.id_namespace));
        let element_motion = motion(element_id.clone());
        apply_click_event(
            element,
            element_id,
            accessibility_id,
            click,
            accessibility,
            runtime,
            window_id,
            element_motion,
            window_control,
            item_drag_source,
            states.press(),
        )
    }
}
