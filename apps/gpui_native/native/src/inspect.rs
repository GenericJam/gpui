//! Live inspection of running windows (`GPUI.Inspector`): where each element was laid
//! out in the last complete frame, real pointer, key and text input dispatched into a
//! window as the platform would (independent of which window has focus), and the
//! window's place on screen and pixels.
//!
//! Layout recording is off until the first `inspect_layout` (or `GPUI_INSPECT=1`), so a
//! window that nobody inspects pays nothing. While on, every container, text run and
//! image records its bounds, paint order and (containers) interactive features each
//! frame; a frame's layout is published when its last element has been prepainted.

use crate::*;
#[cfg(any(feature = "components", test))]
use std::sync::atomic::AtomicU64;
use std::sync::atomic::{AtomicBool, Ordering};

/// One element as laid out in a frame. Coordinates are window points (the space
/// pointer input uses), origin at the window content's top-left.
#[derive(Clone, Debug, NifMap)]
pub(crate) struct InspectElement {
    /// The element's stable `id`, when it has one.
    pub(crate) id: Option<String>,
    /// Pre-order position in the rendered tree (every element and text run counts).
    pub(crate) index: u32,
    pub(crate) tag: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) width: f64,
    pub(crate) height: f64,
    /// Prepaint order in the frame: a later element is drawn over an earlier one.
    pub(crate) order: u32,
    /// Interactions the element handles: `click`, `drag_source`, `drop_target`,
    /// `file_drop` (takes files dragged in from outside the app), `pointer`, `focus`,
    /// `scroll`.
    pub(crate) features: Vec<String>,
    pub(crate) role: Option<String>,
    pub(crate) label: Option<String>,
    /// A text run's text, in full even when it is drawn truncated.
    pub(crate) text: Option<String>,
    /// A text run drawn shortened with an ellipsis (`truncate`): `text` is more than shows.
    pub(crate) truncated: bool,
    /// Whether the element (a text input: its field) has keyboard focus.
    pub(crate) focused: bool,
    /// A text input's current text; an option's value.
    pub(crate) value: Option<String>,
    /// A part of a control drawn outside the rendered tree (an open select's option):
    /// the control's tree position. `index` is then the part's row among its parts.
    pub(crate) owner: Option<u32>,
    /// The clip in force where the element is painted, `[x, y, width, height]`: the
    /// bounds of its clipping and scrolling ancestors intersected, else the window's.
    pub(crate) clip: Vec<f64>,
    /// A text run's color in force, sRGB `[r, g, b, a]` from 0 to 1.
    pub(crate) color: Option<Vec<f64>>,
    /// A text run's font size in points and weight (100 to 900).
    pub(crate) font_size: Option<f64>,
    pub(crate) font_weight: Option<f64>,
    /// A container's own background: a solid color as `[r, g, b, a]`, or `[]` when it is
    /// painted with something that is no single color (a gradient, a pattern).
    pub(crate) background: Option<Vec<f64>>,
    /// A pan/zoom viewport's view: `[pan_x, pan_y, scale, zoom]` (`UI.pan_zoom`).
    pub(crate) pan_zoom: Option<Vec<f64>>,
    /// A scroll container's `[offset_x, offset_y, max_x, max_y]`: how far its content is
    /// scrolled and can be, in window points.
    pub(crate) scroll: Option<Vec<f64>>,
    /// A scroll container's scrollbar thumb, `[x, y, width, height]`, while it is drawn.
    pub(crate) scrollbar: Option<Vec<f64>>,
    /// The interaction states that hold now for a container with state styles or a group
    /// (`element::state_style::InteractionProbe`): `hover`, `active`, `focus`,
    /// `focus-visible`, `focus-within`.
    pub(crate) interaction: Vec<String>,
}

/// What scrolls a scrollable element, read when it is recorded.
#[derive(Clone)]
pub(crate) enum InspectScroll {
    /// A scroll container's (or a uniform list's) handle: its bounds are the handle's (the
    /// container's own are recorded inside its scrolled content and move with it).
    Handle {
        handle: gpui::ScrollHandle,
        scrollbar: crate::element::scroll::Scrollbar,
    },
    /// A virtual collection's list (`UI.virtual_collection`): its bounds are the list's
    /// viewport, once it has been laid out.
    #[cfg_attr(not(feature = "components"), allow(dead_code))]
    List(gpui::ListState),
    /// A data table's rows (a uniform list's handle) and columns, which scroll sideways on
    /// their own: its bounds are the rows' view.
    #[cfg_attr(not(feature = "components"), allow(dead_code))]
    Grid {
        rows: gpui::ScrollHandle,
        columns: gpui::ScrollHandle,
        scrollbar: crate::element::scroll::Scrollbar,
    },
}

impl InspectScroll {
    /// The scrolled view's bounds; a list's are `bounds` (the element's own) until the list
    /// has been laid out.
    fn view(&self, bounds: gpui::Bounds<gpui::Pixels>) -> gpui::Bounds<gpui::Pixels> {
        match self {
            Self::Handle { handle, .. } => handle.bounds(),
            Self::Grid { rows, .. } => rows.bounds(),
            Self::List(list) => {
                let view = list.viewport_bounds();
                if view.size.width > gpui::px(0.0) && view.size.height > gpui::px(0.0) {
                    view
                } else {
                    bounds
                }
            }
        }
    }

    /// Whether what it scrolls is laid out after its record, which is under it: a virtual
    /// collection's list, and the rows a scrollbar is drawn over.
    fn laid_out_later(&self) -> bool {
        use crate::element::scroll::Scrollbar;

        match self {
            Self::List(_list) => true,
            Self::Handle { scrollbar, .. } | Self::Grid { scrollbar, .. } => {
                *scrollbar == Scrollbar::Over
            }
        }
    }

    /// Its view, how far it is scrolled and can be, and its scrollbar's thumb, for a
    /// content origin of `origin`.
    fn drawn(
        &self,
        bounds: gpui::Bounds<gpui::Pixels>,
        origin: gpui::Point<gpui::Pixels>,
        ui_scale: f32,
    ) -> DrawnScroll {
        use crate::element::scroll;

        let view = self.view(bounds);
        let (rows, columns, scrollbar) = match self {
            Self::Handle { handle, scrollbar } => (handle, None, *scrollbar),
            // The rows scroll down, the columns sideways.
            Self::Grid {
                rows,
                columns,
                scrollbar,
            } => (rows, Some(columns), *scrollbar),
            Self::List(list) => {
                return DrawnScroll {
                    view,
                    scroll: list_scroll(list),
                    thumb: None,
                }
            }
        };
        let (offset, max) = scroll::position(rows);
        let sideways = columns.unwrap_or(rows);
        let positive = |value: f32| if value > 0.0 { value as f64 } else { 0.0 };
        let thumb = scroll::thumb(
            scroll::view(rows, columns),
            offset,
            max,
            scrollbar,
            ui_scale,
        )
        .map(|(_track, thumb)| {
            vec![
                f32::from(thumb.origin.x - origin.x) as f64,
                f32::from(thumb.origin.y - origin.y) as f64,
                f32::from(thumb.size.width) as f64,
                f32::from(thumb.size.height) as f64,
            ]
        });
        DrawnScroll {
            view,
            scroll: vec![
                positive(-f32::from(sideways.offset().x)),
                offset as f64,
                positive(f32::from(sideways.max_offset().x)),
                max as f64,
            ],
            thumb,
        }
    }
}

struct DrawnScroll {
    view: gpui::Bounds<gpui::Pixels>,
    /// `InspectElement::scroll`.
    scroll: Vec<f64>,
    /// `InspectElement::scrollbar`.
    thumb: Option<Vec<f64>>,
}

/// What an element contributes to the layout, besides its bounds.
#[derive(Default)]
pub(crate) struct InspectMeta {
    pub(crate) id: Option<String>,
    pub(crate) index: u32,
    pub(crate) tag: String,
    pub(crate) features: Vec<String>,
    pub(crate) role: Option<String>,
    pub(crate) label: Option<String>,
    pub(crate) text: Option<String>,
    /// The handle saying whether it is focused; else the one registered under its id.
    pub(crate) focus: Option<gpui::FocusHandle>,
    /// The `input_values` key of a text input's current text.
    pub(crate) value_key: Option<String>,
    /// A value that doesn't change while it is shown (an option's).
    pub(crate) value: Option<String>,
    /// `InspectElement::owner`.
    pub(crate) owner: Option<u32>,
    /// A container's background (`InspectElement::background`).
    pub(crate) background: Option<Vec<f64>>,
    /// A text run's layout, prepainted before its record: what it draws of `text`.
    pub(crate) drawn: Option<gpui::TextLayout>,
    /// `InspectElement::pan_zoom`.
    pub(crate) pan_zoom: Option<Vec<f64>>,
    /// `InspectElement::scroll` and `scrollbar`.
    pub(crate) scroll: Option<InspectScroll>,
}

/// What a record observed while the element was prepainted.
struct Observed {
    focused: bool,
    value: Option<String>,
    clip: Vec<f64>,
    text: Option<TextLook>,
    truncated: bool,
    scroll: Option<Vec<f64>>,
    scrollbar: Option<Vec<f64>>,
    interaction: Vec<String>,
}

/// The text style in force where a text run is prepainted.
struct TextLook {
    color: Vec<f64>,
    font_size: f64,
    font_weight: f64,
}

/// sRGB `[r, g, b, a]` from 0 to 1.
fn rgba(color: gpui::Hsla) -> Vec<f64> {
    let rgba = gpui::Rgba::from(color);
    vec![rgba.r as f64, rgba.g as f64, rgba.b as f64, rgba.a as f64]
}

/// A style's background as `InspectElement::background` records it.
pub(crate) fn background_of(fill: Option<&gpui::Fill>) -> Option<Vec<f64>> {
    let background = fill?.color()?;
    Some(background.as_solid().map(rgba).unwrap_or_default())
}

impl InspectMeta {
    /// A text run or image: no id, no interactions.
    pub(crate) fn leaf(
        index: usize,
        tag: &str,
        label: Option<String>,
        text: Option<String>,
    ) -> Self {
        Self {
            id: None,
            index: index as u32,
            tag: tag.to_string(),
            features: Vec::new(),
            role: None,
            label,
            text,
            focus: None,
            value_key: None,
            value: None,
            owner: None,
            background: None,
            drawn: None,
            pan_zoom: None,
            scroll: None,
        }
    }
}

#[derive(Default)]
struct WindowLayout {
    /// Whether anything in the window had keyboard focus when the frame ended.
    focus: bool,
    building: Vec<InspectElement>,
    published: Vec<InspectElement>,
    /// The tree generation the frame being built draws, and the published one drew.
    building_generation: u64,
    generation: u64,
    /// The window draw (counted by the content layer's begin markers) the frame being
    /// built belongs to, and the published one: a dialog layer stands in the window's
    /// layout only when it was drawn in the content's latest draw (a closed dialog's
    /// content can stay mounted, no longer drawn).
    draws: u64,
    /// Counts dialog layers as they prepaint in the current draw so nested/stacked
    /// dialogs preserve paint order.
    layer_seq: u64,
    building_draw: u64,
    published_draw: u64,
    building_order: u64,
    published_order: u64,
    frame: u64,
    /// The frame's publish marker has run.
    closed: bool,
    viewport: (f64, f64),
}

/// What a record belongs to: `CONTENT_LAYER` (0) for a window's own content, or a unique
/// per-dialog layer id (`allocate_layer/0`) for each open dialog.
pub(crate) const CONTENT_LAYER: u64 = 0;

thread_local! {
    /// The layer of the root being rendered: observers created meanwhile record into it.
    static LAYER: std::cell::Cell<u64> = const { std::cell::Cell::new(CONTENT_LAYER) };
    /// The generation of the window tree being rendered.
    static GENERATION: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

/// Runs `render`, the rendering of a window's tree of `generation`, so the observers it
/// creates record into `layer`.
pub(crate) fn in_layer<R>(layer: u64, generation: u64, render: impl FnOnce() -> R) -> R {
    let previous = LAYER.with(|current| current.replace(layer));
    let previous_generation = GENERATION.with(|current| current.replace(generation));
    let result = render();
    LAYER.with(|current| current.set(previous));
    GENERATION.with(|current| current.set(previous_generation));
    result
}

pub(crate) fn current_layer() -> u64 {
    LAYER.with(|current| current.get())
}

/// The generation of the window tree being rendered (`in_layer`): a dialog's content is
/// part of it.
#[cfg(feature = "components")]
pub(crate) fn current_generation() -> u64 {
    GENERATION.with(|current| current.get())
}

pub(crate) type LayerKey = (u64, u64);

pub(crate) struct Inspector {
    enabled: AtomicBool,
    #[cfg(any(feature = "components", test))]
    next_dialog_layer: AtomicU64,
    layers: Mutex<HashMap<LayerKey, WindowLayout>>,
    /// Items to scroll into view, by window and lazy collection id: the item's position
    /// among the collection's items (`request_reveal`).
    reveals: Mutex<HashMap<(u64, String), usize>>,
}

/// A published layout: the frame number, the window's content size in points, its
/// elements in paint order (open dialogs after the window's own), whether anything
/// had keyboard focus (an element the layout records or not), and the generation of the
/// window tree the frame drew.
pub(crate) struct WindowSnapshot {
    pub(crate) frame: u64,
    pub(crate) viewport: (f64, f64),
    pub(crate) elements: Vec<InspectElement>,
    pub(crate) focus: bool,
    pub(crate) generation: u64,
}

impl Inspector {
    pub(crate) fn new() -> Self {
        let enabled = std::env::var_os("GPUI_INSPECT").is_some_and(|v| v == "1");
        if enabled {
            draw_menus();
        }
        Self {
            enabled: AtomicBool::new(enabled),
            #[cfg(any(feature = "components", test))]
            next_dialog_layer: AtomicU64::new(1),
            layers: Mutex::new(HashMap::new()),
            reveals: Mutex::new(HashMap::new()),
        }
    }

    /// Allocates a unique layer id for a dialog root so sibling and nested dialogs never
    /// share a layer.
    #[cfg(any(feature = "components", test))]
    pub(crate) fn allocate_layer(&self) -> u64 {
        self.next_dialog_layer.fetch_add(1, Ordering::Relaxed)
    }

    /// Asks the lazy collection `collection` of `window_id` (a virtual list) to scroll its
    /// item at `position` among its items to the top of its view when it next renders: an
    /// item it doesn't draw, which the wheel would take many turns to reach while the
    /// list measures the items it passes.
    pub(crate) fn request_reveal(&self, window_id: u64, collection: String, position: usize) {
        if let Ok(mut reveals) = self.reveals.lock() {
            reveals.insert((window_id, collection), position);
        }
    }

    /// The item position `request_reveal` asked `collection` to scroll to, once.
    #[cfg_attr(not(feature = "components"), allow(dead_code))]
    pub(crate) fn take_reveal(&self, window_id: u64, collection: &str) -> Option<usize> {
        let mut reveals = self.reveals.lock().ok()?;
        if reveals.is_empty() {
            return None;
        }
        reveals.remove(&(window_id, collection.to_string()))
    }

    pub(crate) fn enabled(&self) -> bool {
        self.enabled.load(Ordering::Acquire)
    }

    /// Turns recording on; true when it was off (the caller should request a frame).
    pub(crate) fn enable(&self) -> bool {
        draw_menus();
        !self.enabled.swap(true, Ordering::AcqRel)
    }

    fn begin_frame(&self, key: LayerKey, viewport: (f64, f64), generation: u64) {
        if let Ok(mut layers) = self.layers.lock() {
            let content = layers.entry((key.0, CONTENT_LAYER)).or_default();
            if key.1 == CONTENT_LAYER {
                content.draws += 1;
                content.layer_seq = 0;
            } else {
                content.layer_seq += 1;
            }
            let draw = content.draws;
            let order = content.layer_seq;
            let layout = layers.entry(key).or_default();
            layout.building.clear();
            layout.closed = false;
            layout.viewport = viewport;
            layout.building_generation = generation;
            layout.building_draw = draw;
            layout.building_order = order;
        }
    }

    /// Starts a dialog layer's frame only if its `dialog_panel_observer` hasn't already
    /// started it for the window's current draw (so `panel_observer` stays first in the
    /// dialog's layer, while standalone dialog roots still start cleanly).
    fn begin_layer_if_needed(&self, key: LayerKey, viewport: (f64, f64), generation: u64) {
        let already_started = self.layers.lock().ok().is_some_and(|layers| {
            let Some(draw) = layers
                .get(&(key.0, CONTENT_LAYER))
                .map(|content| content.draws)
            else {
                return false;
            };
            layers
                .get(&key)
                .is_some_and(|layout| layout.building_draw == draw && !layout.closed)
        });
        if !already_started {
            self.begin_frame(key, viewport, generation);
        }
    }

    fn record(
        &self,
        key: LayerKey,
        meta: &InspectMeta,
        bounds: gpui::Bounds<gpui::Pixels>,
        observed: Observed,
    ) {
        if let Ok(mut layers) = self.layers.lock() {
            let layout = layers.entry(key).or_default();
            // Deferred elements (popovers, menus) are prepainted after the root, past the
            // frame's end marker: they belong to the frame just published.
            let target = if layout.closed {
                &mut layout.published
            } else {
                &mut layout.building
            };
            let order = target.len() as u32;
            let (color, font_size, font_weight) = match observed.text {
                Some(look) => (
                    Some(look.color),
                    Some(look.font_size),
                    Some(look.font_weight),
                ),
                None => (None, None, None),
            };
            target.push(InspectElement {
                id: meta.id.clone(),
                index: meta.index,
                tag: meta.tag.clone(),
                x: f32::from(bounds.origin.x) as f64,
                y: f32::from(bounds.origin.y) as f64,
                width: f32::from(bounds.size.width) as f64,
                height: f32::from(bounds.size.height) as f64,
                order,
                features: meta.features.clone(),
                role: meta.role.clone(),
                label: meta.label.clone(),
                text: meta.text.clone(),
                truncated: observed.truncated,
                focused: observed.focused,
                value: observed.value,
                owner: meta.owner,
                clip: observed.clip,
                color,
                font_size,
                font_weight,
                background: meta.background.clone(),
                pan_zoom: meta.pan_zoom.clone(),
                scroll: observed.scroll,
                scrollbar: observed.scrollbar,
                interaction: observed.interaction,
            });
        }
    }

    /// Sets the interaction states of the element at tree position `index` in `key`'s
    /// last record of it (`interaction_observer`, once they are known while painting).
    fn set_interaction(&self, key: LayerKey, index: u32, interaction: Vec<String>) {
        if let Ok(mut layers) = self.layers.lock() {
            if let Some(layout) = layers.get_mut(&key) {
                let target = if layout.closed {
                    &mut layout.published
                } else {
                    &mut layout.building
                };
                // A part drawn outside the tree (an open select's option row) counts its
                // `index` among its parts: only the tree's own record is the element's.
                if let Some(element) = target
                    .iter_mut()
                    .rev()
                    .find(|e| e.index == index && e.owner.is_none())
                {
                    element.interaction = interaction;
                }
            }
        }
    }

    /// Sets the bounds and scroll of the scrollable element at tree position `index` in
    /// `key`'s last record of it (a list's, once it has been laid out).
    fn set_scroll(
        &self,
        key: LayerKey,
        index: u32,
        bounds: gpui::Bounds<gpui::Pixels>,
        scroll: Vec<f64>,
        thumb: Option<Vec<f64>>,
    ) {
        if let Ok(mut layers) = self.layers.lock() {
            if let Some(layout) = layers.get_mut(&key) {
                let target = if layout.closed {
                    &mut layout.published
                } else {
                    &mut layout.building
                };
                if let Some(element) = target
                    .iter_mut()
                    .rev()
                    .find(|e| e.index == index && e.owner.is_none())
                {
                    element.x = f32::from(bounds.origin.x) as f64;
                    element.y = f32::from(bounds.origin.y) as f64;
                    element.width = f32::from(bounds.size.width) as f64;
                    element.height = f32::from(bounds.size.height) as f64;
                    element.scroll = Some(scroll);
                    element.scrollbar = thumb;
                }
            }
        }
    }

    /// Publishes the window's current draw, its content and any open dialogs' together, so
    /// a reader never sees one without the other. Dialog layers from a different tree
    /// generation (for example, a dialog removed from the tree while still animating out)
    /// are left out. `focus` is whether anything in the window has keyboard focus.
    fn publish(&self, window_id: u64, focus: bool) {
        if let Ok(mut layers) = self.layers.lock() {
            let Some((draw, content_generation)) = layers
                .get(&(window_id, CONTENT_LAYER))
                .map(|content| (content.draws, content.building_generation))
            else {
                return;
            };
            for ((id, layer), layout) in layers.iter_mut() {
                if *id != window_id || layout.building_draw != draw {
                    continue;
                }
                if *layer != CONTENT_LAYER && layout.building_generation != content_generation {
                    layout.building.clear();
                    layout.closed = true;
                    continue;
                }
                layout.published = std::mem::take(&mut layout.building);
                layout.generation = layout.building_generation;
                layout.published_draw = draw;
                layout.published_order = layout.building_order;
                layout.closed = true;
                layout.focus = focus;
                layout.frame += 1;
            }
        }
    }

    pub(crate) fn snapshot(&self, window_id: u64) -> Option<WindowSnapshot> {
        let layers = self.layers.lock().ok()?;
        let content = layers.get(&(window_id, CONTENT_LAYER))?;
        let mut elements = content.published.clone();
        let generation = content.generation;

        // Open dialogs drawn in the same window draw as the content, in paint order.
        if content.published_draw > 0 {
            let mut dialogs: Vec<_> = layers
                .iter()
                .filter(|((id, layer), dialog)| {
                    *id == window_id
                        && *layer != CONTENT_LAYER
                        && dialog.published_draw == content.published_draw
                        && dialog.generation == generation
                })
                .collect();
            dialogs.sort_by_key(|((_id, layer), dialog)| (dialog.published_order, *layer));

            for (_key, dialog) in dialogs {
                let offset = elements.len() as u32;
                elements.extend(dialog.published.iter().map(|element| InspectElement {
                    order: element.order + offset,
                    ..element.clone()
                }));
            }
        }
        Some(WindowSnapshot {
            frame: content.frame,
            viewport: content.viewport,
            elements,
            focus: content.focus,
            generation,
        })
    }

    /// The frame number `snapshot` would report for `window_id` (0 before any).
    pub(crate) fn frame(&self, window_id: u64) -> u64 {
        let Ok(layers) = self.layers.lock() else {
            return 0;
        };
        layers
            .get(&(window_id, CONTENT_LAYER))
            .map_or(0, |layout| layout.frame)
    }

    pub(crate) fn forget(&self, window_id: u64) {
        if let Ok(mut layers) = self.layers.lock() {
            layers.retain(|(id, _layer), _layout| *id != window_id);
        }
        if let Ok(mut reveals) = self.reveals.lock() {
            reveals.retain(|(id, _collection), _position| *id != window_id);
        }
    }

    /// A dialog closed: its content is no longer on screen.
    pub(crate) fn forget_layer(&self, window_id: u64, layer: u64) {
        if let Ok(mut layers) = self.layers.lock() {
            layers.remove(&(window_id, layer));
        }
    }
}

/// What a control component (button, input, checkbox, select, combobox, switch) or a text
/// surface records: its id, kind and label. Components draw their own elements, so their
/// parent records their bounds (`children_recorder`). None for other nodes.
#[cfg(feature = "components")]
pub(crate) fn component_meta(
    node: &ElementNode,
    index: usize,
    window_id: u64,
    namespace: &str,
) -> Option<InspectMeta> {
    // A text input reads what it shows now, not what the view last rendered.
    let value_key = match node {
        ElementNode::InputComponent(n) if !n.masked => Some(
            crate::element::component::form::input_value_key(window_id, namespace, &n.id),
        ),
        _ => None,
    };
    let no_label = String::new();
    let (tag, id, label, features): (&str, &String, &String, &[&str]) = match node {
        ElementNode::ButtonComponent(n) => ("ui_button", &n.id, &n.label, &["click", "focus"]),
        ElementNode::InputComponent(n) => ("ui_input", &n.id, &n.label, &["focus"]),
        ElementNode::CheckboxComponent(n) => ("ui_checkbox", &n.id, &n.label, &["click"]),
        ElementNode::SelectComponent(n) => ("ui_select", &n.id, &n.label, &["click", "focus"]),
        ElementNode::ComboboxComponent(n) => ("ui_combobox", &n.id, &n.label, &["click", "focus"]),
        ElementNode::SwitchComponent(n) => ("ui_switch", &n.id, &n.label, &["click"]),
        ElementNode::SliderComponent(n) => ("ui_slider", &n.id, &n.label, &["click"]),
        ElementNode::RadioGroupComponent(n) => ("ui_radio_group", &n.id, &n.label, &["click"]),
        ElementNode::TabsComponent(n) => ("ui_tabs", &n.id, &no_label, &["click"]),
        ElementNode::ProgressComponent(n) => (
            "ui_progress",
            &n.id,
            n.label.as_ref().unwrap_or(&no_label),
            &[],
        ),
        // Targetable (`compose`, `focus`) and reporting its focus; its text is its buffer's.
        ElementNode::TextSurface(n) => ("text_surface", &n.id, &no_label, &[]),
        _ => return None,
    };
    Some(InspectMeta {
        id: Some(id.clone()),
        index: index as u32,
        tag: tag.to_string(),
        features: features.iter().map(|f| f.to_string()).collect(),
        role: None,
        label: (!label.is_empty()).then(|| label.clone()),
        text: None,
        focus: None,
        value_key,
        value: None,
        owner: None,
        background: None,
        drawn: None,
        pan_zoom: None,
        scroll: None,
    })
}

#[cfg(not(feature = "components"))]
pub(crate) fn component_meta(
    _node: &ElementNode,
    _index: usize,
    _window_id: u64,
    _namespace: &str,
) -> Option<InspectMeta> {
    None
}

/// Records the bounds of a container's component children, given as (position among the
/// container's children, meta) pairs. A scroll container passes its handle: gpui gives
/// such a container's listener no bounds, and the handle's are laid out, not scrolled.
pub(crate) fn children_recorder(
    metas: Vec<(usize, InspectMeta)>,
    scroll: Option<gpui::ScrollHandle>,
    runtime: SharedRuntime,
    window_id: u64,
) -> impl Fn(Vec<gpui::Bounds<gpui::Pixels>>, &mut gpui::Window, &mut gpui::App) + 'static {
    let key = (window_id, current_layer());
    move |bounds, window, _cx| {
        for (position, meta) in &metas {
            let child = match &scroll {
                Some(handle) => handle.bounds_for_item(*position).map(|child| gpui::Bounds {
                    origin: child.origin + handle.offset(),
                    size: child.size,
                }),
                None => bounds.get(*position).copied(),
            };
            if let Some(child) = child {
                observe(&runtime, key, meta, child, window, Vec::new());
            }
        }
    }
}

/// Records `meta` at `bounds` with what the window says about it now: whether it has
/// focus, a text input's text, the clip in force and, for a scroll container, its offset.
fn observe(
    runtime: &SharedRuntime,
    key: LayerKey,
    meta: &InspectMeta,
    bounds: gpui::Bounds<gpui::Pixels>,
    window: &gpui::Window,
    interaction: Vec<String>,
) {
    let registered = || {
        let id = meta.id.as_ref()?;
        let handles = runtime.focus_handles.lock().ok()?;
        handles.get(&(key.0, id.clone())).cloned()
    };
    let focused = meta
        .focus
        .clone()
        .or_else(registered)
        .is_some_and(|handle| handle.is_focused(window));
    let value = meta
        .value_key
        .as_ref()
        .and_then(|value_key| {
            let values = runtime.input_values.lock().ok()?;
            values.get(value_key).cloned()
        })
        .or_else(|| meta.value.clone());
    // Positions are the content's (see `crate::window::content_bounds`), like captures.
    let origin = crate::window::content_bounds(window).origin;
    let mask = window.content_mask().bounds;
    let clip = vec![
        f32::from(mask.origin.x - origin.x) as f64,
        f32::from(mask.origin.y - origin.y) as f64,
        f32::from(mask.size.width) as f64,
        f32::from(mask.size.height) as f64,
    ];
    // A text run is prepainted inside its own and its ancestors' text styles.
    let text = meta.text.as_ref().map(|_text| {
        let style = window.text_style();
        TextLook {
            color: rgba(style.color),
            font_size: f32::from(style.font_size.to_pixels(window.rem_size())) as f64,
            font_weight: style.font_weight.0 as f64,
        }
    });
    // The layout joins its lines with newlines as the text has them, so it differs from
    // the text only where truncation cut it short.
    let truncated = match (&meta.drawn, &meta.text) {
        (Some(drawn), Some(text)) => drawn.text() != *text,
        _ => false,
    };
    let (bounds, scroll, scrollbar) = match &meta.scroll {
        Some(view) => {
            let drawn = view.drawn(bounds, origin, runtime.ui_scale());
            (drawn.view, Some(drawn.scroll), drawn.thumb)
        }
        None => (bounds, None, None),
    };
    runtime.inspector.record(
        key,
        meta,
        gpui::Bounds {
            origin: bounds.origin - origin,
            size: bounds.size,
        },
        Observed {
            focused,
            value,
            clip,
            text,
            truncated,
            scroll,
            scrollbar,
            interaction,
        },
    );
}

/// An `element_observer` that also records which of a container's interaction states hold
/// (`InspectElement::interaction`), and follows its presses to tell.
pub(crate) fn interaction_observer(
    meta: InspectMeta,
    probe: crate::element::InteractionProbe,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::AnyElement {
    use gpui::IntoElement;

    let layer = (window_id, current_layer());
    let element = (
        window_id,
        meta.id
            .clone()
            .unwrap_or_else(|| format!("#{}", meta.index)),
    );
    let index = meta.index;
    let registered = meta.id.clone();
    let paint_runtime = runtime.clone();
    gpui::canvas(
        move |bounds, window, _cx| {
            observe(&runtime, layer, &meta, bounds, window, Vec::new());
            // A scroll container's view, not its scrolled content (as `observe` records).
            let bounds = meta
                .scroll
                .as_ref()
                .map_or(bounds, |scroll| scroll.view(bounds));
            window.insert_hitbox(bounds, gpui::HitboxBehavior::Normal)
        },
        move |_bounds, hitbox, window, cx| {
            // gpui hit-tests a frame between its prepaint and its paint: the states are
            // known now, and join the record just made.
            let registered = registered.and_then(|id| {
                let handles = paint_runtime.focus_handles.lock().ok()?;
                handles.get(&(window_id, id)).cloned()
            });
            let states = probe.states(&element, registered, &hitbox, window, cx);
            paint_runtime
                .inspector
                .set_interaction(layer, index, states);
            crate::element::InteractionProbe::track_press(element, hitbox, window)
        },
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

/// Context menus (a text field's Cut / Copy / Paste) are drawn in the window from now on
/// instead of by the operating system: an OS menu runs a modal loop that blocks the app
/// until a person dismisses it, and the inspector can see and drive a drawn one
/// (`menu_observer`).
pub(crate) fn draw_menus() {
    #[cfg(feature = "components")]
    gpui_component::native_menu::set_drawn_menus(true);
}

/// Records an open popup menu (role `menu`) and its items (role `menuitem`, or
/// `menuitemcheckbox` when checked), which gpui-component draws outside the rendered tree:
/// installed with `gpui_component::menu::observe_menus`. A menu is recorded with its
/// entity id as `index`; its items with that as `owner` and their row as `index`.
#[cfg(feature = "components")]
pub(crate) fn menu_observer(
    menu: u64,
    part: gpui_component::menu::MenuPart,
    window: &mut gpui::Window,
    _cx: &mut gpui::App,
) -> Option<gpui::AnyElement> {
    use gpui_component::menu::MenuPart;

    let (runtime, window_id) = crate::record::owner(window)?;
    if !runtime.inspector.enabled() {
        return None;
    }
    let menu = menu as u32;
    let meta = match part {
        MenuPart::Menu => InspectMeta {
            index: menu,
            tag: "popup_menu".to_string(),
            role: Some("menu".to_string()),
            ..Default::default()
        },
        MenuPart::Item {
            row,
            label,
            disabled,
            checked,
            submenu: _,
        } => InspectMeta {
            index: row as u32,
            owner: Some(menu),
            tag: "popup_menu_item".to_string(),
            features: if disabled {
                Vec::new()
            } else {
                vec!["click".to_string()]
            },
            role: Some(
                match checked {
                    true => "menuitemcheckbox",
                    false => "menuitem",
                }
                .to_string(),
            ),
            label: Some(label.to_string()),
            ..Default::default()
        },
    };
    Some(layer_observer(meta, runtime, (window_id, CONTENT_LAYER)))
}

/// An absolutely positioned, zero-paint child that records its parent's bounds.
pub(crate) fn element_observer(
    meta: InspectMeta,
    runtime: SharedRuntime,
    window_id: u64,
) -> gpui::AnyElement {
    layer_observer(meta, runtime, (window_id, current_layer()))
}

/// A list's scroll record (`InspectElement::scroll`): it scrolls vertically only.
fn list_scroll(list: &gpui::ListState) -> Vec<f64> {
    let offset = -f32::from(list.scroll_px_offset_for_scrollbar().y);
    let max = f32::from(list.max_offset_for_scrollbar().y);
    let positive = |value: f32| if value > 0.0 { value as f64 } else { 0.0 };
    vec![0.0, positive(offset), 0.0, positive(max)]
}

/// An `element_observer` recording into `key`'s layer: for what is drawn outside the
/// render of the root that owns it (an open select's options).
pub(crate) fn layer_observer(
    meta: InspectMeta,
    runtime: SharedRuntime,
    key: LayerKey,
) -> gpui::AnyElement {
    use gpui::IntoElement;

    // A list recorded before its items (under them) is laid out after its record: it
    // measures the items it brings into view and keeps its scroll within them then. Its
    // view and scroll are read again once it has been, as it is painted.
    let later = meta
        .scroll
        .clone()
        .filter(InspectScroll::laid_out_later)
        .map(|scroll| (meta.index, scroll));
    let paint_runtime = runtime.clone();
    gpui::canvas(
        move |bounds, window, _cx| observe(&runtime, key, &meta, bounds, window, Vec::new()),
        move |bounds, _prepaint, window, _cx| {
            if let Some((index, scroll)) = &later {
                let origin = crate::window::content_bounds(window).origin;
                let drawn = scroll.drawn(bounds, origin, paint_runtime.ui_scale());
                paint_runtime.inspector.set_scroll(
                    key,
                    *index,
                    gpui::Bounds {
                        origin: drawn.view.origin - origin,
                        size: drawn.view.size,
                    },
                    drawn.scroll,
                    drawn.thumb,
                );
            }
        },
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

/// Starts a dialog's own layer for the current draw (at the generation of `content_state`)
/// and records the dialog panel itself as its first element, under its content and close
/// button.
#[cfg(feature = "components")]
pub(crate) fn dialog_panel_observer(
    meta: InspectMeta,
    runtime: SharedRuntime,
    window_id: u64,
    dialog_layer: u64,
    content_state: crate::SharedWindow,
) -> gpui::AnyElement {
    use gpui::IntoElement;

    let key = (window_id, dialog_layer);
    gpui::canvas(
        move |bounds, window, _cx| {
            let size = crate::window::content_bounds(window).size;
            runtime.inspector.begin_frame(
                key,
                (f32::from(size.width) as f64, f32::from(size.height) as f64),
                content_state.tree_generation(),
            );
            observe(&runtime, key, &meta, bounds, window, Vec::new());
        },
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .inset_0()
    .into_any_element()
}

/// Wraps a root (a window's content, or a dialog's) drawn from the window's tree of
/// `generation` so each frame's layout starts empty before its first element is
/// prepainted. The content publishes the window's layout as it is painted: gpui prepaints
/// everything first, including open dialogs and deferred overlays drawn over the content.
pub(crate) fn frame_bracket(
    element: gpui::AnyElement,
    runtime: SharedRuntime,
    window_id: u64,
    layer: u64,
    generation: u64,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement};

    if !runtime.inspector.enabled() {
        return element;
    }
    let key = (window_id, layer);
    let begin_runtime = runtime.clone();
    let begin = gpui::canvas(
        move |_bounds, window, _cx| {
            let size = crate::window::content_bounds(window).size;
            let viewport = (f32::from(size.width) as f64, f32::from(size.height) as f64);
            if layer == CONTENT_LAYER {
                begin_runtime
                    .inspector
                    .begin_frame(key, viewport, generation);
            } else {
                begin_runtime
                    .inspector
                    .begin_layer_if_needed(key, viewport, generation);
            }
        },
        |_bounds, _prepaint, _window, _cx| {},
    )
    .absolute()
    .size_full();
    let publish = (layer == CONTENT_LAYER).then(|| {
        gpui::canvas(
            |_bounds, _window, _cx| {},
            move |_bounds, _prepaint, window, cx| {
                let focus = window.focused(cx).is_some();
                runtime.inspector.publish(window_id, focus)
            },
        )
        .absolute()
        .size_full()
    });

    gpui::div()
        .relative()
        .size_full()
        .child(begin)
        .child(element)
        .children(publish)
        .into_any_element()
}

/// Pointer, key or text input to dispatch into a window, in window points.
pub(crate) struct InjectedInput {
    pub(crate) kind: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) button: String,
    pub(crate) modifiers: Vec<String>,
    /// A keystroke (`key`), the text to type (`text`), the id to focus (`focus`), the lazy
    /// collection to scroll (`reveal`), the phase of a gesture's step (`pinch`, `touch`
    /// and `scroll`: `start`, `move`, `end` or `cancel`; a `scroll` without one is a
    /// wheel's turn) or the text an input method composes or commits (`compose_mark`,
    /// `compose_commit`).
    pub(crate) key: String,
    /// A wheel turn in points; a pinch step's magnification in `delta_x` (0.1 enlarges
    /// by a tenth, -0.1 shrinks by a tenth), as the platform reports a trackpad pinch;
    /// the selection within composed text (`compose_mark`), its start in `delta_x` and
    /// end in `delta_y`, in UTF-16 code units as input methods count.
    pub(crate) delta_x: f64,
    pub(crate) delta_y: f64,
    /// A press or release's click count: 2 is the second click of a double click. For
    /// `reveal`, the item's position among the collection's items; for `touch`, which
    /// finger.
    pub(crate) clicks: usize,
    /// The files a file drag from outside the app carries (`file_enter`).
    pub(crate) paths: Vec<String>,
}

/// One step of injected input: a platform event, a keystroke delivered as the platform
/// would (key bindings first, then the focused text input, as typing does), a key going
/// down without its release (`is_held`: an auto-repeat of a key held down), or what the
/// window system does to a window: resize it (content size in points), bring it to the
/// front, move keyboard focus to the element registered under an id, clear focus, or
/// change its state (`crate::window_state`); or an input method's edit of the focused
/// text input (`Composition`).
pub(crate) enum InjectedAction {
    Platform(gpui::PlatformInput),
    Keystroke(gpui::Keystroke),
    KeyDown {
        keystroke: gpui::Keystroke,
        is_held: bool,
    },
    Resize(gpui::Size<gpui::Pixels>),
    Activate,
    Focus(String),
    Blur,
    /// Scroll a lazy collection to an item (`Inspector::request_reveal`).
    Reveal {
        collection: String,
        position: usize,
    },
    Compose(Composition),
    Window(crate::window_state::WindowOp),
}

/// What a platform's input method (IME) does to the focused text input while a person
/// composes text (Japanese, Chinese or Korean input, an accent's dead key), through the
/// input handler it edits (`Window::with_input_handler`, a vendored-gpui patch): marked
/// text, its commit, or cancelling it.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Composition {
    /// Shows `text` marked (being composed) in place of the marked text, or of the
    /// selection when nothing is marked, with `selected` (UTF-16 offsets in `text`)
    /// selected in it: `replace_and_mark_text_in_range`.
    Mark {
        text: String,
        selected: std::ops::Range<usize>,
    },
    /// Puts `text` in place of the marked text (or of the selection when nothing is
    /// marked), ending the composition: `replace_text_in_range`.
    Commit(String),
    /// Commits the marked text as it is.
    Keep,
    /// Removes the marked text and ends the composition, as an input method cancelling
    /// it does (marks nothing, then unmarks).
    Cancel,
}

impl Composition {
    /// Makes the edit in the focused text input's `handler`.
    pub(crate) fn apply(
        self,
        handler: &mut dyn gpui::InputHandler,
        window: &mut gpui::Window,
        cx: &mut gpui::App,
    ) -> Result<(), String> {
        const NOTHING_MARKED: &str = "nothing_composed: the focused input has no marked text";
        match self {
            Composition::Mark { text, selected } => {
                handler.replace_and_mark_text_in_range(None, &text, Some(selected), window, cx)
            }
            Composition::Commit(text) => handler.replace_text_in_range(None, &text, window, cx),
            Composition::Keep => {
                let marked = handler
                    .marked_text_range(window, cx)
                    .ok_or(NOTHING_MARKED)?;
                let text = handler
                    .text_for_range(marked, &mut None, window, cx)
                    .unwrap_or_default();
                handler.replace_text_in_range(None, &text, window, cx);
            }
            Composition::Cancel => {
                handler
                    .marked_text_range(window, cx)
                    .ok_or(NOTHING_MARKED)?;
                handler.replace_and_mark_text_in_range(None, "", None, window, cx);
                handler.unmark_text(window, cx);
            }
        }
        Ok(())
    }
}

/// A gesture step's phase by name.
fn touch_phase(name: &str) -> Result<gpui::TouchPhase, String> {
    match name {
        "start" => Ok(gpui::TouchPhase::Started),
        "move" => Ok(gpui::TouchPhase::Moved),
        "end" => Ok(gpui::TouchPhase::Ended),
        "cancel" => Ok(gpui::TouchPhase::Cancelled),
        other => Err(format!("unknown phase: {other}")),
    }
}

fn mouse_button(name: &str) -> Option<gpui::MouseButton> {
    match name {
        "left" => Some(gpui::MouseButton::Left),
        "right" => Some(gpui::MouseButton::Right),
        "middle" => Some(gpui::MouseButton::Middle),
        _ => None,
    }
}

fn modifiers(names: &[String]) -> Result<gpui::Modifiers, String> {
    let mut modifiers = gpui::Modifiers::default();
    for name in names {
        match name.to_ascii_lowercase().as_str() {
            "shift" => modifiers.shift = true,
            "alt" | "option" => modifiers.alt = true,
            "ctrl" | "control" => modifiers.control = true,
            "cmd" | "command" | "platform" | "super" | "win" => modifiers.platform = true,
            "primary" | "secondary" if cfg!(target_os = "macos") => modifiers.platform = true,
            "primary" | "secondary" => modifiers.control = true,
            "fn" => modifiers.function = true,
            _ => return Err(format!("unknown_modifier: {name}")),
        }
    }
    Ok(modifiers)
}

/// The actions `input` stands for: one pointer event (a trackpad pinch step, a step of a
/// trackpad's two-finger scroll gesture or a finger on a touch screen among them), one
/// keystroke, a keystroke per character of typed text, a step of a file drag from outside
/// the app, which the platform delivers as `FileDropEvent`s: `file_enter` (with the paths),
/// `file_move`, `file_drop` (released) and `file_exit` (left without dropping), or a change
/// of the window's state: `minimize`, `restore`, `maximize`, `unmaximize`, `fullscreen`,
/// `exit_fullscreen`, `place` (its top-left corner to `x`, `y` screen points) and
/// `display_scale` (every display's scale factor simulated as `x`; 0 ends it).
pub(crate) fn platform_inputs(input: &InjectedInput) -> Result<Vec<InjectedAction>, String> {
    use crate::window_state::WindowOp;
    use InjectedAction::Platform;

    let position = gpui::point(gpui::px(input.x as f32), gpui::px(input.y as f32));
    let held = modifiers(&input.modifiers)?;
    let button = mouse_button(&input.button);
    let click_count = input.clicks.max(1);

    match input.kind.as_str() {
        "move" => Ok(vec![Platform(gpui::PlatformInput::MouseMove(
            gpui::MouseMoveEvent {
                position,
                pressed_button: button,
                modifiers: held,
            },
        ))]),
        "down" => Ok(vec![Platform(gpui::PlatformInput::MouseDown(
            gpui::MouseDownEvent {
                button: button.unwrap_or(gpui::MouseButton::Left),
                position,
                modifiers: held,
                click_count,
                first_mouse: false,
            },
        ))]),
        "up" => Ok(vec![Platform(gpui::PlatformInput::MouseUp(
            gpui::MouseUpEvent {
                button: button.unwrap_or(gpui::MouseButton::Left),
                position,
                modifiers: held,
                click_count,
            },
        ))]),
        // A wheel's turn, or with a phase a step of a two-finger scroll gesture on a
        // trackpad (a swipe), as the platforms report one.
        "scroll" => Ok(vec![Platform(gpui::PlatformInput::ScrollWheel(
            gpui::ScrollWheelEvent {
                position,
                delta: gpui::ScrollDelta::Pixels(gpui::point(
                    gpui::px(input.delta_x as f32),
                    gpui::px(input.delta_y as f32),
                )),
                modifiers: held,
                touch_phase: match input.key.as_str() {
                    "" => gpui::TouchPhase::Moved,
                    phase => touch_phase(phase)?,
                },
            },
        ))]),
        "pinch" => Ok(vec![Platform(gpui::PlatformInput::Pinch(
            gpui::PinchEvent {
                position,
                delta: input.delta_x as f32,
                modifiers: held,
                phase: touch_phase(&input.key)?,
            },
        ))]),
        // A finger on a touch screen: GPUI makes a tap of it a click and a drag a scroll.
        "touch" => Ok(vec![Platform(gpui::PlatformInput::Touch(
            gpui::TouchEvent {
                id: gpui::TouchId(input.clicks as u64),
                phase: touch_phase(&input.key)?,
                position,
                force: None,
            },
        ))]),
        "key" | "key_down" | "key_repeat" | "key_up" if input.key.trim().is_empty() => {
            Err("a key needs a keystroke".to_string())
        }
        "key" | "key_down" | "key_repeat" | "key_up" => {
            let keystroke = gpui::Keystroke::parse(&input.key)
                .map_err(|_| format!("invalid_keystroke: {}", input.key))?;
            Ok(vec![match input.kind.as_str() {
                "key" => InjectedAction::Keystroke(keystroke),
                "key_up" => Platform(gpui::PlatformInput::KeyUp(gpui::KeyUpEvent { keystroke })),
                kind => InjectedAction::KeyDown {
                    keystroke,
                    is_held: kind == "key_repeat",
                },
            }])
        }
        "text" => Ok(input.key.chars().map(typed_keystroke).collect()),
        "resize" if input.x < 1.0 || input.y < 1.0 => {
            Err("a resize needs a width and height".to_string())
        }
        "resize" => Ok(vec![InjectedAction::Resize(gpui::size(
            gpui::px(input.x as f32),
            gpui::px(input.y as f32),
        ))]),
        "activate" => Ok(vec![InjectedAction::Activate]),
        "focus" if input.key.is_empty() => Err("focus needs an element id".to_string()),
        "focus" => Ok(vec![InjectedAction::Focus(input.key.clone())]),
        "reveal" if input.key.is_empty() => Err("reveal needs a collection id".to_string()),
        "reveal" => Ok(vec![InjectedAction::Reveal {
            collection: input.key.clone(),
            position: input.clicks,
        }]),
        "blur" => Ok(vec![InjectedAction::Blur]),
        "minimize" => Ok(vec![InjectedAction::Window(WindowOp::Minimize)]),
        "restore" => Ok(vec![InjectedAction::Window(WindowOp::Restore)]),
        "maximize" => Ok(vec![InjectedAction::Window(WindowOp::Maximize(true))]),
        "unmaximize" => Ok(vec![InjectedAction::Window(WindowOp::Maximize(false))]),
        "fullscreen" => Ok(vec![InjectedAction::Window(WindowOp::Fullscreen(true))]),
        "exit_fullscreen" => Ok(vec![InjectedAction::Window(WindowOp::Fullscreen(false))]),
        "place" => Ok(vec![InjectedAction::Window(WindowOp::Place {
            x: input.x as f32,
            y: input.y as f32,
        })]),
        "display_scale" => Ok(vec![InjectedAction::Window(WindowOp::DisplayScale(
            (input.x != 0.0).then_some(input.x as f32),
        ))]),
        "file_enter" if input.paths.is_empty() => Err("a file drag needs paths".to_string()),
        "file_enter" => Ok(vec![Platform(gpui::PlatformInput::FileDrop(
            gpui::FileDropEvent::Entered {
                position,
                paths: gpui::ExternalPaths(
                    input.paths.iter().map(std::path::PathBuf::from).collect(),
                ),
            },
        ))]),
        "file_move" => Ok(vec![Platform(gpui::PlatformInput::FileDrop(
            gpui::FileDropEvent::Pending { position },
        ))]),
        "file_drop" => Ok(vec![Platform(gpui::PlatformInput::FileDrop(
            gpui::FileDropEvent::Submit { position },
        ))]),
        "file_exit" => Ok(vec![Platform(gpui::PlatformInput::FileDrop(
            gpui::FileDropEvent::Exited,
        ))]),
        "compose_mark" => {
            let length = input.key.encode_utf16().count();
            let (start, end) = (input.delta_x, input.delta_y);
            if !(0.0 <= start && start <= end && end <= length as f64) {
                return Err(format!(
                    "a composition's selection {start}..{end} is outside its text (0..{length})"
                ));
            }
            Ok(vec![InjectedAction::Compose(Composition::Mark {
                text: input.key.clone(),
                selected: start as usize..end as usize,
            })])
        }
        "compose_commit" => Ok(vec![InjectedAction::Compose(Composition::Commit(
            input.key.clone(),
        ))]),
        "compose_keep" => Ok(vec![InjectedAction::Compose(Composition::Keep)]),
        "compose_cancel" => Ok(vec![InjectedAction::Compose(Composition::Cancel)]),
        other => Err(format!("unknown_input_kind: {other}")),
    }
}

/// `input` at its position in the window: injected positions are the content's, which
/// starts at `content` (see `crate::window::content_bounds`).
pub(crate) fn to_window_position(
    mut input: gpui::PlatformInput,
    content: gpui::Point<gpui::Pixels>,
) -> gpui::PlatformInput {
    match &mut input {
        gpui::PlatformInput::MouseDown(event) => event.position += content,
        gpui::PlatformInput::MouseUp(event) => event.position += content,
        gpui::PlatformInput::MouseMove(event) => event.position += content,
        gpui::PlatformInput::ScrollWheel(event) => event.position += content,
        gpui::PlatformInput::Pinch(event) => event.position += content,
        gpui::PlatformInput::Touch(event) => event.position += content,
        gpui::PlatformInput::FileDrop(
            gpui::FileDropEvent::Entered { position, .. }
            | gpui::FileDropEvent::Pending { position }
            | gpui::FileDropEvent::Submit { position },
        ) => *position += content,
        _ => {}
    }
    input
}

/// The keystroke typing `character` produces.
fn typed_keystroke(character: char) -> InjectedAction {
    let keystroke = match character {
        '\n' => gpui::Keystroke::parse("enter").expect("enter is a keystroke"),
        '\t' => gpui::Keystroke::parse("tab").expect("tab is a keystroke"),
        ' ' => gpui::Keystroke {
            modifiers: gpui::Modifiers::default(),
            key: "space".into(),
            key_char: Some(" ".into()),
        },
        character => gpui::Keystroke {
            modifiers: gpui::Modifiers {
                shift: character.is_uppercase(),
                ..Default::default()
            },
            key: character.to_lowercase().to_string(),
            key_char: Some(character.to_string()),
        },
    };
    InjectedAction::Keystroke(keystroke)
}

pub(crate) fn inspect_layout_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
) -> NifResult<Term<'a>> {
    let newly_enabled = runtime.state.inspector.enable();
    let snapshot = runtime.state.inspector.snapshot(window_id);
    let (frame, (width, height), elements, focus, generation) = match snapshot {
        Some(snapshot) => (
            snapshot.frame,
            snapshot.viewport,
            snapshot.elements,
            snapshot.focus,
            snapshot.generation,
        ),
        None => (0, (0.0, 0.0), Vec::new(), false, 0),
    };
    let layout = InspectLayout {
        window_id,
        frame,
        newly_enabled,
        width,
        height,
        elements,
        focus,
        generation,
    };
    Ok((atoms::ok(), layout).encode(env))
}

#[derive(NifMap)]
struct InspectLayout {
    window_id: u64,
    frame: u64,
    newly_enabled: bool,
    width: f64,
    height: f64,
    elements: Vec<InspectElement>,
    /// Whether anything in the window has keyboard focus, recorded element or not.
    focus: bool,
    /// The generation of the window tree the frame drew (`update_window`'s reply); 0 when
    /// unknown (an open dialog's content was drawn from another one).
    generation: u64,
}

/// `names` is `[kind, button, key, paths...]` (a file drag's paths follow the key) and
/// `numbers` is `[x, y, delta_x, delta_y, clicks]` (the NIF boundary takes them packed to
/// keep its arity small).
pub(crate) fn inject_input_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
    names: Vec<String>,
    numbers: Vec<f64>,
    modifiers: Vec<String>,
) -> NifResult<Term<'a>> {
    let mut names = names.into_iter();
    let (Some(kind), Some(button), Some(key), Ok([x, y, delta_x, delta_y, clicks])) = (
        names.next(),
        names.next(),
        names.next(),
        <[f64; 5]>::try_from(numbers),
    ) else {
        return Err(rustler::Error::BadArg);
    };
    let input = InjectedInput {
        kind,
        x,
        y,
        button,
        modifiers,
        key,
        delta_x,
        delta_y,
        clicks: clicks as usize,
        paths: names.collect(),
    };
    let inputs = match platform_inputs(&input) {
        Ok(inputs) => inputs,
        Err(reason) => return Ok((atoms::error(), reason).encode(env)),
    };
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::Inject {
        runtime_id: runtime.id,
        window_id,
        inputs,
        reply,
    };

    encode_command_result(
        env,
        execute_window_command(&runtime, command, receiver).map(|()| atoms::ok()),
    )
}

/// A display: GPUI's id for it, its bounds in screen points (`[x, y, width, height]`),
/// the part of them windows get (`visible`: less the menu bar, dock, taskbar or panels)
/// and whether it is the primary one.
#[derive(Clone, Debug, NifMap)]
pub(crate) struct DisplayInfo {
    pub(crate) id: u64,
    pub(crate) bounds: Vec<f64>,
    pub(crate) visible: Vec<f64>,
    pub(crate) primary: bool,
}

fn rect(bounds: gpui::Bounds<gpui::Pixels>) -> Vec<f64> {
    [
        bounds.origin.x,
        bounds.origin.y,
        bounds.size.width,
        bounds.size.height,
    ]
    .map(|value| f32::from(value) as f64)
    .to_vec()
}

/// The app's displays, the primary one first.
pub(crate) fn displays(cx: &gpui::App) -> Vec<DisplayInfo> {
    let primary = cx.primary_display().map(|display| display.id());
    let mut displays = cx
        .displays()
        .into_iter()
        .map(|display| DisplayInfo {
            id: u64::from(display.id()),
            bounds: rect(display.bounds()),
            visible: rect(display.visible_bounds()),
            primary: Some(display.id()) == primary,
        })
        .collect::<Vec<_>>();
    displays.sort_by_key(|display| !display.primary);
    displays
}

/// Where a window is: its platform, its bounds on screen in points, the size of its
/// content now (window points) and its scale factor; its state (minimized, maximized,
/// fullscreen, the display it is on) and the app's displays; and what the platform knows
/// it by: its native handle, the process, its DPI, the application icon it shows and the
/// app id.
#[derive(Clone, Debug, NifMap)]
pub(crate) struct WindowInfo {
    pub(crate) platform: String,
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) width: f64,
    pub(crate) height: f64,
    pub(crate) content_width: f64,
    pub(crate) content_height: f64,
    pub(crate) scale: f64,
    /// Whether `scale` is simulated (`GPUI.Inspector.display_scale`).
    pub(crate) scale_simulated: bool,
    pub(crate) focused: bool,
    /// `nil` where the platform doesn't tell (Wayland).
    pub(crate) minimized: Option<bool>,
    pub(crate) maximized: bool,
    pub(crate) fullscreen: bool,
    /// The id of the display the window is on (see `displays`).
    pub(crate) display: Option<u64>,
    pub(crate) displays: Vec<DisplayInfo>,
    /// The platform's handle for the window in hex: the `HWND`, the X11 window id, the
    /// Wayland `wl_surface` or the macOS `NSView`; `nil` for a window without one.
    pub(crate) handle: Option<String>,
    /// The operating system process the window belongs to.
    pub(crate) pid: u32,
    /// Windows: the window's DPI (`GetDpiForWindow`); elsewhere, and while a scale is
    /// simulated, 96 × the scale factor.
    pub(crate) dpi: u32,
    pub(crate) icon: crate::app_icon::WindowIcon,
    /// The id the platform knows the application by (`crate::app_identity::app_id`).
    pub(crate) app_id: Option<String>,
}

/// `identity` is the application identity's id when one was applied; `icon` the
/// installed application icon.
pub(crate) fn window_info(
    window: &gpui::Window,
    cx: &gpui::App,
    identity: Option<&str>,
    icon: &crate::app_icon::SharedIcon,
) -> WindowInfo {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let bounds = window.bounds();
    let (x, y) = crate::ui_scale::content_origin(window)
        .unwrap_or((f32::from(bounds.origin.x), f32::from(bounds.origin.y)));
    let content = window.viewport_size();
    // gpui's inherent `Window::window_handle` returns its own handle type; the platform
    // handle comes from the raw-window-handle trait. A window without one is the
    // platform's own (Linux's `headless` with no display to open windows on).
    let raw = HasWindowHandle::window_handle(window)
        .map(|handle| handle.as_raw())
        .ok();
    let platform = match raw {
        Some(RawWindowHandle::Xlib(_) | RawWindowHandle::Xcb(_)) => "x11".to_string(),
        Some(RawWindowHandle::Wayland(_)) => "wayland".to_string(),
        Some(RawWindowHandle::AppKit(_)) => "macos".to_string(),
        Some(RawWindowHandle::Win32(_)) => "windows".to_string(),
        _ => match cx.compositor_name() {
            "" => "unknown".to_string(),
            name => name.to_lowercase(),
        },
    };
    let scale = window.scale_factor() as f64;
    let scale_simulated = crate::window_state::simulated_scale().is_some();
    let state = crate::window_state::state(window, cx);
    WindowInfo {
        platform,
        x: x as f64,
        y: y as f64,
        width: f32::from(bounds.size.width) as f64,
        height: f32::from(bounds.size.height) as f64,
        content_width: f32::from(content.width) as f64,
        content_height: f32::from(content.height) as f64,
        scale,
        scale_simulated,
        focused: window.is_window_active(),
        minimized: state.minimized,
        maximized: state.maximized,
        fullscreen: state.fullscreen,
        display: state.display,
        displays: displays(cx),
        handle: raw.and_then(native_handle),
        pid: std::process::id(),
        dpi: raw
            .filter(|_| !scale_simulated)
            .and_then(window_dpi)
            .unwrap_or((scale * 96.0).round() as u32),
        icon: crate::app_icon::on_window(icon, window),
        app_id: crate::app_identity::app_id(identity),
    }
}

/// The platform's handle for a window, in hex.
// An X11 window id is a `c_ulong`: 64 bits on Linux, where the cast does nothing, and 32
// on Windows, where `cargo check` of every target needs it.
#[allow(clippy::unnecessary_cast)]
fn native_handle(raw: raw_window_handle::RawWindowHandle) -> Option<String> {
    use raw_window_handle::RawWindowHandle;

    let value = match raw {
        RawWindowHandle::Win32(handle) => handle.hwnd.get() as u64,
        // `window` is a C `unsigned long`: u64 on Linux and macOS, u32 on Windows.
        #[allow(clippy::unnecessary_cast)]
        RawWindowHandle::Xlib(handle) => handle.window as u64,
        RawWindowHandle::Xcb(handle) => handle.window.get() as u64,
        RawWindowHandle::Wayland(handle) => handle.surface.as_ptr() as usize as u64,
        RawWindowHandle::AppKit(handle) => handle.ns_view.as_ptr() as usize as u64,
        _ => return None,
    };
    Some(format!("0x{value:X}"))
}

/// The window's DPI as Windows reports it.
#[cfg(target_os = "windows")]
fn window_dpi(raw: raw_window_handle::RawWindowHandle) -> Option<u32> {
    let raw_window_handle::RawWindowHandle::Win32(handle) = raw else {
        return None;
    };
    let hwnd = windows::Win32::Foundation::HWND(handle.hwnd.get() as *mut std::ffi::c_void);
    match unsafe { windows::Win32::UI::HiDpi::GetDpiForWindow(hwnd) } {
        0 => None,
        dpi => Some(dpi),
    }
}

#[cfg(not(target_os = "windows"))]
fn window_dpi(_raw: raw_window_handle::RawWindowHandle) -> Option<u32> {
    None
}

/// The window's place on screen.
pub(crate) fn inspect_window_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
) -> NifResult<Term<'a>> {
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::Describe {
        runtime_id: runtime.id,
        window_id,
        reply,
    };
    encode_command_result(
        env,
        execute_window_command_with_timeout(
            &runtime,
            command,
            receiver,
            std::time::Duration::from_secs(5),
        ),
    )
}

/// A window's content in its last frame, rendered again offscreen (whether or not the
/// window is visible or covered), in device pixels, with the window's scale factor.
pub(crate) struct CapturedFrame {
    pub(crate) image: image::RgbaImage,
    pub(crate) scale: f32,
}

/// The name of the platform GPUI started with (`App::compositor_name`: on Linux "X11",
/// "Wayland" or "headless"), once it has.
static PLATFORM: std::sync::OnceLock<&'static str> = std::sync::OnceLock::new();

/// Notes the platform GPUI started with. Called once, on the GPUI thread.
pub(crate) fn platform_started(name: &'static str) {
    let _ = PLATFORM.set(name);
}

/// Why windows can't be captured here, if they can't: a build without the `inspect`
/// feature, or Linux's headless platform, which GPUI opens when neither `DISPLAY` nor
/// `WAYLAND_DISPLAY` is set and whose windows have no renderer. Before GPUI has started,
/// the platform it will open is the one Linux's environment names.
pub(crate) fn capture_unavailable() -> Option<String> {
    if !cfg!(feature = "inspect") {
        return Some("capture_unsupported: built without the inspect feature".to_string());
    }
    #[cfg(target_os = "linux")]
    {
        let platform = PLATFORM
            .get()
            .copied()
            .unwrap_or_else(crate::gpui::guess_compositor);
        if platform.eq_ignore_ascii_case("headless") {
            return Some(
                "capture_unavailable: there is no display to render windows on (neither DISPLAY \
                 nor WAYLAND_DISPLAY is set, so GPUI runs Linux's headless platform, whose \
                 windows draw nothing); run the app with a display, e.g. under xvfb-run"
                    .to_string(),
            );
        }
    }
    None
}

/// The `capture_support` NIF: `{:ok, nil}` when windows can be captured, else
/// `{:error, reason}`.
pub(crate) fn capture_support_impl(env: Env<'_>) -> NifResult<Term<'_>> {
    Ok(match capture_unavailable() {
        None => (atoms::ok(), None::<String>).encode(env),
        Some(reason) => (atoms::error(), reason).encode(env),
    })
}

/// Renders `window`'s last frame offscreen and keeps its content: the platform renders
/// the whole surface, client-side decorations included. Runs on the GPUI thread.
#[cfg(feature = "inspect")]
pub(crate) fn capture_frame(window: &gpui::Window) -> Result<CapturedFrame, String> {
    if let Some(reason) = capture_unavailable() {
        return Err(reason);
    }
    let image = window
        .render_to_image()
        .map_err(|error| format!("capture_failed: {error:#}"))?;
    let scale = window.scale_factor();
    let content = crate::window::content_bounds(window);
    let [x, y, width, height] = crop_region(
        [
            f32::from(content.origin.x) as f64,
            f32::from(content.origin.y) as f64,
            f32::from(content.size.width) as f64,
            f32::from(content.size.height) as f64,
        ],
        scale as f64,
        image.dimensions(),
    )?;
    let image = if (x, y, width, height) == (0, 0, image.width(), image.height()) {
        image
    } else {
        image::imageops::crop_imm(&image, x, y, width, height).to_image()
    };
    Ok(CapturedFrame { image, scale })
}

#[cfg(not(feature = "inspect"))]
pub(crate) fn capture_frame(_window: &gpui::Window) -> Result<CapturedFrame, String> {
    Err("capture_unsupported: built without the inspect feature".to_string())
}

/// The device-pixel region `[x, y, width, height]` (window points, scaled by `scale`)
/// covers in an image of `size` pixels: outward to whole pixels and clipped to the image.
fn crop_region(rect: [f64; 4], scale: f64, size: (u32, u32)) -> Result<[u32; 4], String> {
    let [x, y, width, height] = rect;
    let clamp = |value: f64, max: u32| value.clamp(0.0, max as f64) as u32;
    let left = clamp((x * scale).floor(), size.0);
    let top = clamp((y * scale).floor(), size.1);
    let right = clamp(((x + width) * scale).ceil(), size.0);
    let bottom = clamp(((y + height) * scale).ceil(), size.1);
    if right <= left || bottom <= top {
        return Err("empty_capture: the rect is outside the window".to_string());
    }
    Ok([left, top, right - left, bottom - top])
}

#[derive(NifMap)]
struct CapturedWindow<'a> {
    png: rustler::Binary<'a>,
    width: u32,
    height: u32,
    scale: f64,
}

/// A window's pixels as PNG, rendered by gpui itself (no screen capture): the whole
/// window for an empty `rect`, else `[x, y, width, height]` of it in window points.
pub(crate) fn capture_window_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
    rect: Vec<f64>,
) -> NifResult<Term<'a>> {
    let rect = match rect.len() {
        0 => None,
        _ => Some(<[f64; 4]>::try_from(rect).map_err(|_| rustler::Error::BadArg)?),
    };
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::Capture {
        runtime_id: runtime.id,
        window_id,
        reply,
    };
    let frame = match execute_window_command_with_timeout(
        &runtime,
        command,
        receiver,
        std::time::Duration::from_secs(10),
    ) {
        Ok(frame) => frame,
        Err(reason) => return Ok((atoms::error(), reason).encode(env)),
    };
    let size = frame.image.dimensions();
    let image = match rect.map(|rect| crop_region(rect, frame.scale as f64, size)) {
        None => frame.image,
        Some(Ok([x, y, width, height])) => {
            image::imageops::crop_imm(&frame.image, x, y, width, height).to_image()
        }
        Some(Err(reason)) => return Ok((atoms::error(), reason).encode(env)),
    };

    let mut png = Vec::new();
    if let Err(error) = image.write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
    {
        return Ok((atoms::error(), format!("png_encode_failed: {error}")).encode(env));
    }
    let mut binary = rustler::OwnedBinary::new(png.len()).ok_or(rustler::Error::BadArg)?;
    binary.as_mut_slice().copy_from_slice(&png);
    let captured = CapturedWindow {
        png: binary.release(env),
        width: image.width(),
        height: image.height(),
        scale: frame.scale as f64,
    };
    Ok((atoms::ok(), captured).encode(env))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input(kind: &str, button: &str, key: &str, modifiers: &[&str]) -> InjectedInput {
        InjectedInput {
            kind: kind.into(),
            x: 10.0,
            y: 20.0,
            button: button.into(),
            modifiers: modifiers.iter().map(|m| m.to_string()).collect(),
            key: key.into(),
            delta_x: 0.0,
            delta_y: -40.0,
            clicks: 1,
            paths: Vec::new(),
        }
    }

    fn observed() -> Observed {
        Observed {
            focused: false,
            value: None,
            clip: Vec::new(),
            text: None,
            truncated: false,
            scroll: None,
            scrollbar: None,
            interaction: Vec::new(),
        }
    }

    /// One window draw of tree `generation`: the content with an element, and any open
    /// dialogs' layers (`(layer_id, generation, tag)`).
    fn draw_layers(inspector: &Inspector, generation: u64, dialogs: &[(u64, u64, &str)]) {
        let bounds = gpui::Bounds::default();
        inspector.begin_frame((1, CONTENT_LAYER), (100.0, 100.0), generation);
        inspector.record(
            (1, CONTENT_LAYER),
            &InspectMeta::leaf(0, "div", None, None),
            bounds,
            observed(),
        );
        for &(layer, dialog_gen, tag) in dialogs {
            inspector.begin_frame((1, layer), (100.0, 100.0), dialog_gen);
            inspector.record(
                (1, layer),
                &InspectMeta::leaf(layer as usize, tag, None, None),
                bounds,
                observed(),
            );
        }
        inspector.publish(1, false);
    }

    #[test]
    fn a_dialog_no_longer_drawn_leaves_the_layout_and_its_generation_alone() {
        let inspector = Inspector::new();
        let dialog = inspector.allocate_layer();
        draw_layers(&inspector, 1, &[(dialog, 1, "ui_dialog")]);
        let open = inspector.snapshot(1).unwrap();
        assert_eq!((open.elements.len(), open.generation), (2, 1));

        // Closed, its content stays mounted but isn't drawn: the window's draws of later
        // trees are of the content alone, named by their own generation.
        draw_layers(&inspector, 2, &[]);
        let closed = inspector.snapshot(1).unwrap();
        assert_eq!((closed.elements.len(), closed.generation), (1, 2));
        assert!(closed.frame > open.frame);

        // Open again: in the layout from its next draw on.
        draw_layers(&inspector, 3, &[(dialog, 3, "ui_dialog")]);
        let reopened = inspector.snapshot(1).unwrap();
        assert_eq!((reopened.elements.len(), reopened.generation), (2, 3));
    }

    #[test]
    fn nested_dialogs_preserve_paint_order_and_stale_generation_dialogs_are_excluded() {
        let inspector = Inspector::new();
        let outer = inspector.allocate_layer();
        let inner = inspector.allocate_layer();
        assert_ne!(outer, inner);

        // Both outer and inner dialogs drawn in generation 2 appear in paint order after content.
        draw_layers(
            &inspector,
            2,
            &[(outer, 2, "outer_dialog"), (inner, 2, "inner_dialog")],
        );
        let snap = inspector.snapshot(1).unwrap();
        let tags: Vec<&str> = snap.elements.iter().map(|e| e.tag.as_str()).collect();
        assert_eq!(tags, vec!["div", "outer_dialog", "inner_dialog"]);
        assert_eq!(
            snap.elements.iter().map(|e| e.order).collect::<Vec<_>>(),
            vec![0, 1, 2]
        );
        assert_eq!(snap.generation, 2);

        // Generation 3: inner is animating out (still at generation 2), outer stays at 3.
        draw_layers(
            &inspector,
            3,
            &[(outer, 3, "outer_dialog"), (inner, 2, "inner_dialog")],
        );
        let snap = inspector.snapshot(1).unwrap();
        let tags: Vec<&str> = snap.elements.iter().map(|e| e.tag.as_str()).collect();
        assert_eq!(tags, vec!["div", "outer_dialog"]);
        assert_eq!(snap.generation, 3);

        // Forgetting one dialog layer leaves the other intact.
        inspector.forget_layer(1, inner);
        let after_forget = inspector.snapshot(1).unwrap();
        assert_eq!(after_forget.elements.len(), 2);
    }

    #[test]
    fn a_file_drag_enters_with_its_paths_moves_and_drops_at_window_positions() {
        assert!(platform_inputs(&input("file_enter", "", "", &[])).is_err());

        let mut enter = input("file_enter", "", "", &[]);
        enter.paths = vec!["/tmp/a.txt".into(), "/tmp/b c.png".into()];
        let content = gpui::point(gpui::px(0.), gpui::px(28.));
        let [InjectedAction::Platform(entered)] = &platform_inputs(&enter).unwrap()[..] else {
            panic!("entering is one file drop event");
        };
        let gpui::PlatformInput::FileDrop(gpui::FileDropEvent::Entered { position, paths }) =
            to_window_position(entered.clone(), content)
        else {
            panic!("entering is FileDropEvent::Entered");
        };
        assert_eq!(position, gpui::point(gpui::px(10.), gpui::px(48.)));
        assert_eq!(
            paths.paths(),
            &[
                std::path::PathBuf::from("/tmp/a.txt"),
                std::path::PathBuf::from("/tmp/b c.png")
            ]
        );

        let at = gpui::point(gpui::px(10.), gpui::px(48.));
        let in_window = |kind: &str| match &platform_inputs(&input(kind, "", "", &[])).unwrap()[..]
        {
            [InjectedAction::Platform(event)] => to_window_position(event.clone(), content),
            _ => panic!("{kind} is one file drop event"),
        };
        assert!(matches!(
            in_window("file_move"),
            gpui::PlatformInput::FileDrop(gpui::FileDropEvent::Pending { position }) if position == at
        ));
        assert!(matches!(
            in_window("file_drop"),
            gpui::PlatformInput::FileDrop(gpui::FileDropEvent::Submit { position }) if position == at
        ));
        assert!(matches!(
            in_window("file_exit"),
            gpui::PlatformInput::FileDrop(gpui::FileDropEvent::Exited)
        ));
    }

    #[test]
    fn a_move_while_dragging_holds_the_button_and_a_key_is_one_keystroke() {
        let moves = platform_inputs(&input("move", "left", "", &[])).unwrap();
        let [InjectedAction::Platform(gpui::PlatformInput::MouseMove(moved))] = &moves[..] else {
            panic!("a move is one mouse move");
        };
        assert_eq!(moved.pressed_button, Some(gpui::MouseButton::Left));
        assert_eq!(moved.position, gpui::point(gpui::px(10.), gpui::px(20.)));

        let keys = platform_inputs(&input("key", "", "shift-tab", &[])).unwrap();
        assert!(matches!(
            &keys[..],
            [InjectedAction::Keystroke(keystroke)]
                if keystroke.modifiers.shift && keystroke.key == "tab"
        ));
    }

    #[test]
    fn a_held_key_goes_down_repeats_and_comes_up() {
        let held = |kind| platform_inputs(&input(kind, "", "space", &[])).unwrap();
        assert!(matches!(
            &held("key_down")[..],
            [InjectedAction::KeyDown { keystroke, is_held: false }] if keystroke.key == "space"
        ));
        assert!(matches!(
            &held("key_repeat")[..],
            [InjectedAction::KeyDown { keystroke, is_held: true }] if keystroke.key == "space"
        ));
        assert!(matches!(
            &held("key_up")[..],
            [InjectedAction::Platform(gpui::PlatformInput::KeyUp(up))] if up.keystroke.key == "space"
        ));
        assert!(platform_inputs(&input("key_repeat", "", " ", &[])).is_err());
    }

    #[test]
    fn typed_text_is_one_keystroke_per_character_carrying_it() {
        let typed = platform_inputs(&input("text", "", "aB é", &[])).unwrap();
        let typed: Vec<_> = typed
            .iter()
            .map(|action| match action {
                InjectedAction::Keystroke(keystroke) => (
                    keystroke.key.clone(),
                    keystroke.key_char.clone(),
                    keystroke.modifiers.shift,
                ),
                _other => panic!("typing is keystrokes"),
            })
            .collect();
        assert_eq!(typed.len(), 4);
        assert_eq!(typed[0].1.as_deref(), Some("a"));
        assert_eq!(typed[1].1.as_deref(), Some("B"));
        assert_eq!(typed[2].0, "space");
        assert_eq!(typed[3].1.as_deref(), Some("é"));
    }

    #[test]
    fn primary_is_the_platform_modifier() {
        let presses = platform_inputs(&input("down", "left", "", &["primary", "shift"])).unwrap();
        let [InjectedAction::Platform(gpui::PlatformInput::MouseDown(down))] = &presses[..] else {
            panic!("a press is one mouse down");
        };
        assert!(down.modifiers.shift);
        assert_eq!(down.modifiers.platform, cfg!(target_os = "macos"));
        assert_eq!(down.modifiers.control, !cfg!(target_os = "macos"));
    }

    #[test]
    fn a_double_click_is_a_second_press_and_release_with_click_count_two() {
        let mut second = input("down", "left", "", &[]);
        second.clicks = 2;
        let [InjectedAction::Platform(gpui::PlatformInput::MouseDown(down))] =
            &platform_inputs(&second).unwrap()[..]
        else {
            panic!("a press is one mouse down");
        };
        assert_eq!(down.click_count, 2);

        second.kind = "up".into();
        let [InjectedAction::Platform(gpui::PlatformInput::MouseUp(up))] =
            &platform_inputs(&second).unwrap()[..]
        else {
            panic!("a release is one mouse up");
        };
        assert_eq!(up.click_count, 2);
    }

    #[test]
    fn a_pinch_step_is_a_trackpad_pinch_in_its_phase_at_a_window_position() {
        let mut step = input("pinch", "", "move", &["ctrl"]);
        step.delta_x = 0.5;
        let [InjectedAction::Platform(injected)] = &platform_inputs(&step).unwrap()[..] else {
            panic!("a pinch step is one platform input");
        };
        let content = gpui::point(gpui::px(0.0), gpui::px(28.0));
        let gpui::PlatformInput::Pinch(pinch) = to_window_position(injected.clone(), content)
        else {
            panic!("a pinch step is a pinch");
        };
        assert_eq!(pinch.position, gpui::point(gpui::px(10.0), gpui::px(48.0)));
        assert_eq!(pinch.delta, 0.5);
        assert_eq!(pinch.phase, gpui::TouchPhase::Moved);
        assert!(pinch.modifiers.control);

        for (phase, expected) in [
            ("start", gpui::TouchPhase::Started),
            ("end", gpui::TouchPhase::Ended),
            ("cancel", gpui::TouchPhase::Cancelled),
        ] {
            let [InjectedAction::Platform(gpui::PlatformInput::Pinch(pinch))] =
                &platform_inputs(&input("pinch", "", phase, &[])).unwrap()[..]
            else {
                panic!("a pinch step is a pinch");
            };
            assert_eq!(pinch.phase, expected);
        }
        assert!(platform_inputs(&input("pinch", "", "twist", &[])).is_err());
    }

    #[test]
    fn compose_steps_are_input_method_edits_with_utf16_selections() {
        let composition = |input: &InjectedInput| match &platform_inputs(input).unwrap()[..] {
            [InjectedAction::Compose(composition)] => composition.clone(),
            _ => panic!("a compose step is one input method edit"),
        };
        let mut mark = input("compose_mark", "", "にほん", &[]);
        (mark.delta_x, mark.delta_y) = (1.0, 3.0);
        assert_eq!(
            composition(&mark),
            Composition::Mark {
                text: "にほん".into(),
                selected: 1..3
            }
        );
        // Within the composed text, in UTF-16 code units (😀 is two).
        let mut emoji = input("compose_mark", "", "😀", &[]);
        (emoji.delta_x, emoji.delta_y) = (2.0, 2.0);
        assert!(platform_inputs(&emoji).is_ok());
        emoji.delta_y = 3.0;
        assert!(platform_inputs(&emoji).is_err());
        (emoji.delta_x, emoji.delta_y) = (2.0, 1.0);
        assert!(platform_inputs(&emoji).is_err());

        for (kind, expected) in [
            ("compose_commit", Composition::Commit("日本".into())),
            ("compose_keep", Composition::Keep),
            ("compose_cancel", Composition::Cancel),
        ] {
            assert_eq!(composition(&input(kind, "", "日本", &[])), expected);
        }
    }

    #[test]
    fn a_swipe_step_is_a_scroll_in_its_phase_and_a_wheel_turn_has_none() {
        let mut step = input("scroll", "", "start", &[]);
        step.delta_y = -12.0;
        let [InjectedAction::Platform(gpui::PlatformInput::ScrollWheel(scroll))] =
            &platform_inputs(&step).unwrap()[..]
        else {
            panic!("a swipe step is a scroll");
        };
        assert_eq!(scroll.touch_phase, gpui::TouchPhase::Started);
        assert!(matches!(
            scroll.delta,
            gpui::ScrollDelta::Pixels(delta) if delta == gpui::point(gpui::px(0.0), gpui::px(-12.0))
        ));

        let [InjectedAction::Platform(gpui::PlatformInput::ScrollWheel(wheel))] =
            &platform_inputs(&input("scroll", "", "", &[])).unwrap()[..]
        else {
            panic!("a wheel turn is a scroll");
        };
        assert_eq!(wheel.touch_phase, gpui::TouchPhase::Moved);
        assert!(platform_inputs(&input("scroll", "", "fling", &[])).is_err());
    }

    #[test]
    fn a_touch_step_is_a_finger_in_its_phase_at_a_window_position() {
        let mut step = input("touch", "", "end", &[]);
        step.clicks = 3;
        let [InjectedAction::Platform(injected)] = &platform_inputs(&step).unwrap()[..] else {
            panic!("a touch step is one platform input");
        };
        let content = gpui::point(gpui::px(0.0), gpui::px(28.0));
        let gpui::PlatformInput::Touch(touch) = to_window_position(injected.clone(), content)
        else {
            panic!("a touch step is a touch");
        };
        assert_eq!(touch.position, gpui::point(gpui::px(10.0), gpui::px(48.0)));
        assert_eq!(touch.phase, gpui::TouchPhase::Ended);
        assert_eq!(touch.id, gpui::TouchId(3));
        assert!(platform_inputs(&input("touch", "", "", &[])).is_err());
    }

    #[test]
    fn window_states_and_the_display_scale_are_window_actions() {
        use crate::window_state::WindowOp;

        let op = |step: InjectedInput| match &platform_inputs(&step).unwrap()[..] {
            [InjectedAction::Window(op)] => *op,
            _ => panic!("{} is one window action", step.kind),
        };
        assert_eq!(op(input("minimize", "", "", &[])), WindowOp::Minimize);
        assert_eq!(op(input("restore", "", "", &[])), WindowOp::Restore);
        assert_eq!(
            op(input("unmaximize", "", "", &[])),
            WindowOp::Maximize(false)
        );
        assert_eq!(
            op(input("exit_fullscreen", "", "", &[])),
            WindowOp::Fullscreen(false)
        );
        assert_eq!(
            op(input("place", "", "", &[])),
            WindowOp::Place { x: 10.0, y: 20.0 }
        );

        let mut scale = input("display_scale", "", "", &[]);
        scale.x = 1.5;
        assert_eq!(op(scale), WindowOp::DisplayScale(Some(1.5)));
        let mut system = input("display_scale", "", "", &[]);
        system.x = 0.0;
        assert_eq!(op(system), WindowOp::DisplayScale(None));
    }

    #[test]
    fn window_actions_need_their_arguments() {
        let mut resize = input("resize", "", "", &[]);
        resize.x = 640.0;
        resize.y = 480.0;
        assert!(matches!(
            &platform_inputs(&resize).unwrap()[..],
            [InjectedAction::Resize(size)] if *size == gpui::size(gpui::px(640.), gpui::px(480.))
        ));
        resize.y = 0.0;
        assert!(platform_inputs(&resize).is_err());

        assert!(platform_inputs(&input("focus", "", "", &[])).is_err());
        assert!(matches!(
            &platform_inputs(&input("focus", "", "name-field", &[])).unwrap()[..],
            [InjectedAction::Focus(id)] if id == "name-field"
        ));
        assert!(matches!(
            &platform_inputs(&input("blur", "", "", &[])).unwrap()[..],
            [InjectedAction::Blur]
        ));
    }

    #[test]
    fn a_crop_rect_in_points_covers_whole_device_pixels_inside_the_image() {
        // A 2x window: points double, fractional edges round outward.
        assert_eq!(
            crop_region([10.0, 5.5, 20.25, 10.0], 2.0, (400, 300)),
            Ok([20, 11, 41, 20])
        );
        // Clipped to the image; nothing left is an error.
        assert_eq!(
            crop_region([-5.0, 140.0, 400.0, 50.0], 2.0, (400, 300)),
            Ok([0, 280, 400, 20])
        );
        assert!(crop_region([500.0, 0.0, 10.0, 10.0], 1.0, (400, 300)).is_err());
    }

    #[test]
    fn unknown_kinds_and_keystrokes_are_refused() {
        assert!(platform_inputs(&input("wiggle", "", "", &[])).is_err());
        assert!(platform_inputs(&input("key", "", "", &[])).is_err());
    }

    #[test]
    fn modifier_aliases_work_and_unknown_modifiers_are_refused() {
        let all = modifiers(&[
            "Shift".into(),
            "option".into(),
            "control".into(),
            "super".into(),
            "fn".into(),
        ])
        .unwrap();
        assert!(all.shift);
        assert!(all.alt);
        assert!(all.control);
        assert!(all.platform);
        assert!(all.function);

        for alias in ["cmd", "command", "platform", "super", "win"] {
            assert!(modifiers(&[alias.into()]).unwrap().platform);
        }
        for alias in ["primary", "secondary"] {
            let parsed = modifiers(&[alias.into()]).unwrap();
            if cfg!(target_os = "macos") {
                assert!(parsed.platform);
            } else {
                assert!(parsed.control);
            }
        }

        let err = modifiers(&["meta".into()]).unwrap_err();
        assert!(err.contains("unknown_modifier: meta"), "got: {err}");
        let err = platform_inputs(&input("down", "left", "", &["meta"]))
            .err()
            .expect("an unknown modifier is refused");
        assert!(err.contains("unknown_modifier: meta"), "got: {err}");
    }

    #[test]
    fn native_handles_read_as_hex() {
        use raw_window_handle::{RawWindowHandle, Win32WindowHandle, XcbWindowHandle};
        use std::num::{NonZeroIsize, NonZeroU32};

        let hwnd = Win32WindowHandle::new(NonZeroIsize::new(0x1A2B).unwrap());
        assert_eq!(
            native_handle(RawWindowHandle::Win32(hwnd)).as_deref(),
            Some("0x1A2B")
        );
        let x11 = XcbWindowHandle::new(NonZeroU32::new(0x0420_0007).unwrap());
        assert_eq!(
            native_handle(RawWindowHandle::Xcb(x11)).as_deref(),
            Some("0x4200007")
        );
    }
}
