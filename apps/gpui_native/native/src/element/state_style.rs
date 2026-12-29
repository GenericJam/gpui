//! State styles (`GPUI.StateStyle`): paint refinements a container takes on while it is
//! hovered, pressed or focused, or while its group is. They go through gpui's own
//! interaction refinements (`hover`, `group_hover`, `active`, `group_active`, `focus`,
//! `focus_visible`), so hit testing and painting stay gpui's. Only paint-only properties
//! are allowed: a state never moves anything.
//!
//! The default keyboard focus ring is here too (`focus_ring`): an inset box shadow, drawn
//! inside the element's bounds over its background, so focus never changes the layout.

use crate::*;

/// The group the Tailwind `group` class (`group: true`) names. Named groups are never
/// empty, so it is distinct from all of them.
const UNNAMED_GROUP: &str = "";

/// The default keyboard focus ring's colour, unless the application gives its own `ring`.
const FOCUS_RING_COLOR: u32 = 0x60a5fa;
const FOCUS_RING_WIDTH: f32 = 2.0;

/// What one state paints differently. Extending it: add the field, decode it in
/// `refinement_value` and paint it in `refine`, and list it in `GPUI.StateStyle`.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct StateRefinement {
    pub(crate) background: Option<u32>,
    pub(crate) color: Option<u32>,
    pub(crate) border_color: Option<u32>,
    pub(crate) opacity: Option<f32>,
    pub(crate) visible: Option<bool>,
}

impl StateRefinement {
    /// `style` with this state's paint over it. A text colour is the element's text
    /// style, which the text inside it inherits.
    pub(crate) fn refine(&self, mut style: gpui::StyleRefinement) -> gpui::StyleRefinement {
        use gpui::Styled;

        if let Some(background) = self.background {
            style = style.bg(gpui::rgba(background));
        }
        if let Some(color) = self.color {
            style = style.text_color(gpui::rgba(color));
        }
        if let Some(border_color) = self.border_color {
            style = style.border_color(gpui::rgba(border_color));
        }
        if let Some(opacity) = self.opacity {
            style = style.opacity(opacity);
        }
        match self.visible {
            Some(true) => style = style.visible(),
            Some(false) => style = style.invisible(),
            None => {}
        }
        style
    }
}

/// A state of a group (an ancestor marked with `group`) rather than of the element.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct GroupState {
    pub(crate) group: String,
    pub(crate) refinement: StateRefinement,
}

/// A container's declared state styles (the `states` style).
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct StateStyles {
    pub(crate) hover: Option<StateRefinement>,
    pub(crate) active: Option<StateRefinement>,
    pub(crate) focus: Option<StateRefinement>,
    pub(crate) focus_visible: Option<StateRefinement>,
    pub(crate) focus_within: Option<StateRefinement>,
    pub(crate) group_hover: Option<GroupState>,
    pub(crate) group_active: Option<GroupState>,
}

/// The states that need the element's id (gpui keeps the pressed state per element).
#[derive(Clone, Debug, Default)]
pub(crate) struct PressStates {
    active: Option<StateRefinement>,
    group_active: Option<GroupState>,
}

impl StateStyles {
    pub(crate) fn press(&self) -> PressStates {
        PressStates {
            active: self.active.clone(),
            group_active: self.group_active.clone(),
        }
    }
}

/// The `group` style: `true` for the unnamed group, else the group's name.
pub(crate) fn group_value(term: Term<'_>) -> Option<String> {
    if matches!(term.decode::<bool>(), Ok(true)) {
        return Some(UNNAMED_GROUP.to_string());
    }
    term.decode::<String>()
        .ok()
        .filter(|name| valid_group_name(name))
}

/// The `states` style: a map from `:hover`, `:active`, `:focus`, `:focus_visible`,
/// `:focus_within`, `:group_hover`, `:group_active` (the unnamed group) or
/// `{:group_hover | :group_active, name}` to a map of paint properties. gpui follows one
/// group per state, so a second group for `group_hover` (or `group_active`) is refused.
pub(crate) fn states_value(term: Term<'_>) -> Option<StateStyles> {
    let mut states = StateStyles::default();
    for (key, value) in rustler::types::map::MapIterator::new(term)? {
        let refinement = refinement_value(value)?;
        let (state, group) = match key.atom_to_string() {
            Ok(state) => (state, None),
            Err(_not_an_atom) => {
                let (state, group) = key.decode::<(Term<'_>, String)>().ok()?;
                let group = Some(group).filter(|name| valid_group_name(name))?;
                (state.atom_to_string().ok()?, Some(group))
            }
        };
        let slot = match (state.as_str(), group) {
            ("hover", None) => &mut states.hover,
            ("active", None) => &mut states.active,
            ("focus", None) => &mut states.focus,
            ("focus_visible", None) => &mut states.focus_visible,
            ("focus_within", None) => &mut states.focus_within,
            ("group_hover", group) => {
                put_group(&mut states.group_hover, group, refinement)?;
                continue;
            }
            ("group_active", group) => {
                put_group(&mut states.group_active, group, refinement)?;
                continue;
            }
            _ => return None,
        };
        *slot = Some(refinement);
    }
    Some(states)
}

fn put_group(
    slot: &mut Option<GroupState>,
    group: Option<String>,
    refinement: StateRefinement,
) -> Option<()> {
    if slot.is_some() {
        return None;
    }
    *slot = Some(GroupState {
        group: group.unwrap_or_else(|| UNNAMED_GROUP.to_string()),
        refinement,
    });
    Some(())
}

fn refinement_value(term: Term<'_>) -> Option<StateRefinement> {
    let mut refinement = StateRefinement::default();
    for (key, value) in rustler::types::map::MapIterator::new(term)? {
        match key.atom_to_string().ok()?.as_str() {
            "background" => refinement.background = Some(color_value(value)?),
            "color" => refinement.color = Some(color_value(value)?),
            "border_color" => refinement.border_color = Some(color_value(value)?),
            "opacity" => {
                refinement.opacity =
                    Some(number_value(value).filter(|opacity| (0.0..=1.0).contains(opacity))?)
            }
            "visibility" => {
                refinement.visible = Some(match atom_string(value)?.as_str() {
                    "visible" => true,
                    "hidden" => false,
                    _ => return None,
                })
            }
            _ => return None,
        }
    }
    Some(refinement)
}

fn valid_group_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
}

/// The keyboard focus ring a control shows when its author gives it no `focus-visible`
/// style: a ring inside its bounds (an inset box shadow, over its background), so taking
/// focus moves nothing. A border would change the box's size or its content's place.
pub(crate) fn focus_ring(
    cx: &gpui::App,
) -> impl Fn(gpui::StyleRefinement) -> gpui::StyleRefinement + 'static {
    use gpui::Styled;

    #[cfg(feature = "components")]
    let given = crate::theme_colors::AppColors::of(cx).ring;
    #[cfg(not(feature = "components"))]
    let given = {
        let _ = cx;
        None
    };
    let color = given.unwrap_or_else(|| gpui::rgb(FOCUS_RING_COLOR).into());
    move |style| {
        style.shadow(vec![gpui::BoxShadow::new(
            gpui::px(0.),
            gpui::px(0.),
            color,
        )
        .spread_radius(gpui::px(FOCUS_RING_WIDTH))
        .inset()])
    }
}

/// A container's group and the state styles gpui decides while painting it: hover, its
/// group's hover, focus and keyboard focus. A keyboard control (`ring`) shows the default
/// focus ring unless the author styles its `focus-visible` state, which replaces it.
pub(crate) fn apply_states(
    mut element: gpui::Div,
    group: Option<String>,
    states: &StateStyles,
    ring: bool,
    cx: &gpui::App,
) -> gpui::Div {
    use gpui::InteractiveElement;

    if let Some(group) = group {
        element = element.group(group);
    }
    if let Some(hover) = states.hover.clone() {
        element = element.hover(move |style| hover.refine(style));
    }
    if let Some(GroupState { group, refinement }) = states.group_hover.clone() {
        element = element.group_hover(group, move |style| refinement.refine(style));
    }
    if let Some(focus) = states.focus.clone() {
        element = element.focus(move |style| focus.refine(style));
    }
    match states.focus_visible.clone() {
        Some(focus_visible) => {
            element = element.focus_visible(move |style| focus_visible.refine(style));
        }
        None if ring => element = element.focus_visible(focus_ring(cx)),
        None => {}
    }
    element
}

/// The pressed states, once the element has the id gpui keeps its pressed state under.
pub(crate) fn apply_press_states(
    mut element: gpui::Stateful<gpui::Div>,
    press: PressStates,
) -> gpui::Stateful<gpui::Div> {
    use gpui::StatefulInteractiveElement;

    if let Some(active) = press.active {
        element = element.active(move |style| active.refine(style));
    }
    if let Some(GroupState { group, refinement }) = press.group_active {
        element = element.group_active(group, move |style| refinement.refine(style));
    }
    element
}

/// CSS `focus-within`: `refinement` while the focus is on the element or inside it.
/// gpui's `in_focus` is the reverse (an element inside the focused one), so it is decided
/// here, from the frame just drawn, with a focus handle the element tracks: `handle` when
/// it already has one (a focus contract's), else one kept for it under `key`. An element
/// that doesn't take focus itself (`takes_focus`) keeps a click on it from focusing it:
/// a click on the padding of a field's box leaves the field focused.
pub(crate) fn apply_focus_within(
    mut element: gpui::Div,
    refinement: &StateRefinement,
    handle: Option<gpui::FocusHandle>,
    key: &str,
    takes_focus: bool,
    context: &mut ElementRenderContext<'_, '_>,
) -> (gpui::Div, gpui::FocusHandle) {
    use gpui::{InteractiveElement, Refineable, Styled};

    let handle = match handle {
        Some(handle) => handle,
        None => {
            let handle = context
                .window
                .use_keyed_state(format!("{key}-focus-within"), context.cx, |_, cx| {
                    cx.focus_handle()
                })
                .read(context.cx)
                .clone();
            element = element.track_focus(&handle);
            if !takes_focus {
                element = element.on_mouse_down(gpui::MouseButton::Left, |_event, window, _cx| {
                    window.prevent_default()
                });
            }
            handle
        }
    };
    if handle.contains_focused(context.window, context.cx) {
        element
            .style()
            .refine(&refinement.refine(gpui::StyleRefinement::default()));
    }
    (element, handle)
}

/// What the inspector asks a container with state styles (or a group) each frame: which
/// of its states hold now (`InspectElement::interaction`).
#[derive(Clone, Default)]
pub(crate) struct InteractionProbe {
    /// The handle saying whether focus is within it (`apply_focus_within`'s), when the
    /// element has none registered under its id.
    pub(crate) focus: Option<gpui::FocusHandle>,
}

thread_local! {
    /// Probed elements pressed now, by (window, element key): gpui's own pressed state is
    /// private to the element, so the probe follows the same press and release.
    static PRESSED: std::cell::RefCell<HashSet<(u64, String)>> =
        std::cell::RefCell::new(HashSet::new());
}

impl InteractionProbe {
    /// Paint (the frame's hit test is known then): which states hold, given the hitbox
    /// inserted over the element while prepainting and the element's registered focus
    /// handle, if any. Hovering is gpui's: the pointer is over the element and nothing in
    /// front blocks it, and keyboard input suspends it.
    pub(crate) fn states(
        &self,
        key: &(u64, String),
        registered: Option<gpui::FocusHandle>,
        hitbox: &gpui::Hitbox,
        window: &gpui::Window,
        cx: &gpui::App,
    ) -> Vec<String> {
        let mut states = Vec::new();
        if hitbox.is_hovered(window) {
            states.push("hover".to_string());
        }
        if PRESSED.with(|pressed| pressed.borrow().contains(key)) {
            states.push("active".to_string());
        }
        if let Some(handle) = registered.or_else(|| self.focus.clone()) {
            if handle.is_focused(window) {
                states.push("focus".to_string());
                if window.last_input_was_keyboard() {
                    states.push("focus-visible".to_string());
                }
            }
            if handle.contains_focused(window, cx) {
                states.push("focus-within".to_string());
            }
        }
        states
    }

    /// Paint: follows presses as gpui's `active` does: a press over the element that
    /// nothing in front took holds until any button is released.
    pub(crate) fn track_press(key: (u64, String), hitbox: gpui::Hitbox, window: &mut gpui::Window) {
        let window_id = key.0;
        window.on_mouse_event(move |_: &gpui::MouseUpEvent, phase, window, _cx| {
            if phase != gpui::DispatchPhase::Capture {
                return;
            }
            let released = PRESSED.with(|pressed| {
                let mut pressed = pressed.borrow_mut();
                let before = pressed.len();
                pressed.retain(|(window, _element)| *window != window_id);
                pressed.len() != before
            });
            if released {
                window.refresh();
            }
        });
        window.on_mouse_event(move |_: &gpui::MouseDownEvent, phase, window, _cx| {
            if phase == gpui::DispatchPhase::Bubble
                && !window.default_prevented()
                && hitbox.is_hovered(window)
                && PRESSED.with(|pressed| pressed.borrow_mut().insert(key.clone()))
            {
                window.refresh();
            }
        });
    }
}
