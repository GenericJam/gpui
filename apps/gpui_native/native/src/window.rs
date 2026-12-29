use crate::*;

#[cfg(feature = "real-gpui")]
pub(crate) type WindowCommandReply = std::sync::mpsc::SyncSender<Result<(), String>>;

#[cfg(feature = "real-gpui")]
pub(crate) type WindowGenerationReply = std::sync::mpsc::SyncSender<Result<u64, String>>;

#[cfg(feature = "real-gpui")]
#[derive(Clone)]
pub(crate) struct CommandBinding {
    id: String,
    shortcut: gpui::KeybindingKeystroke,
    plain_key: bool,
    /// `priority: :window`: the command wins over a focused control's own use of the key
    /// (a focused button's Space / Enter); a focused text field still types it.
    window_priority: bool,
    /// `repeat:`: the key's auto-repeat (the shortcut held down) runs the command again,
    /// reported with `repeat: true`. Off, it runs once per press.
    repeat: bool,
}

#[cfg(feature = "real-gpui")]
impl CommandBinding {
    pub(crate) fn new(id: String, shortcut: String) -> Result<Self, &'static str> {
        if !gpui_core::window_codec::valid_command(&id, &shortcut) {
            return Err("invalid_command");
        }

        let plain_key = gpui_core::window_codec::plain_key_shortcut(&shortcut);
        let shortcut = shortcut
            .split('-')
            .map(|part| if part == "primary" { "secondary" } else { part })
            .collect::<Vec<_>>()
            .join("-");
        let shortcut = gpui::Keystroke::parse(&shortcut).map_err(|_error| "invalid_command")?;

        Ok(Self {
            id,
            shortcut: gpui::KeybindingKeystroke::from_keystroke(shortcut),
            plain_key,
            window_priority: false,
            repeat: true,
        })
    }

    pub(crate) fn with_window_priority(mut self, window_priority: bool) -> Self {
        self.window_priority = window_priority;
        self
    }

    pub(crate) fn with_repeat(mut self, repeat: bool) -> Self {
        self.repeat = repeat;
        self
    }

    fn matches(&self, keystroke: &gpui::Keystroke) -> bool {
        keystroke.should_match(&self.shortcut)
    }
}

/// A menu item chosen (or its shortcut pressed): reported to the window as the command `id`.
#[cfg(feature = "real-gpui")]
#[derive(Clone, PartialEq, Debug, Default, gpui::Action)]
#[action(namespace = gpui_elixir, no_json)]
pub(crate) struct MenuCommand {
    pub(crate) id: String,
}

/// One application menu, parsed from `set_menus` lines.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct MenuSpec {
    pub(crate) name: String,
    pub(crate) items: Vec<MenuItemSpec>,
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) enum MenuItemSpec {
    Separator,
    Command {
        label: String,
        id: String,
        shortcut: Option<String>,
    },
}

/// Parses tab-separated menu lines: `menu<TAB>Name`, `item<TAB>Label<TAB>command<TAB>shortcut`
/// (shortcut may be empty) and `separator`. Items belong to the menu above them.
pub(crate) fn parse_menu_lines(lines: &[String]) -> Result<Vec<MenuSpec>, String> {
    let mut menus: Vec<MenuSpec> = Vec::new();
    for line in lines {
        let fields: Vec<&str> = line.split('\t').collect();
        match fields.as_slice() {
            ["menu", name] if !name.is_empty() => menus.push(MenuSpec {
                name: name.to_string(),
                items: Vec::new(),
            }),
            ["separator"] => menus
                .last_mut()
                .ok_or("separator before any menu")?
                .items
                .push(MenuItemSpec::Separator),
            ["item", label, id, shortcut] if !label.is_empty() && !id.is_empty() => {
                if !shortcut.is_empty() && !gpui_core::window_codec::valid_command(id, shortcut) {
                    return Err(format!("invalid shortcut {shortcut:?}"));
                }
                menus
                    .last_mut()
                    .ok_or("item before any menu")?
                    .items
                    .push(MenuItemSpec::Command {
                        label: label.to_string(),
                        id: id.to_string(),
                        shortcut: (!shortcut.is_empty()).then(|| shortcut.to_string()),
                    })
            }
            _ => return Err(format!("invalid menu line {line:?}")),
        }
    }
    Ok(menus)
}

/// `primary-z` → GPUI's `secondary-z` (Cmd on macOS, Ctrl elsewhere).
pub(crate) fn gpui_keystrokes(shortcut: &str) -> String {
    shortcut
        .split('-')
        .map(|part| if part == "primary" { "secondary" } else { part })
        .collect::<Vec<_>>()
        .join("-")
}

#[cfg(test)]
mod menu_tests {
    use super::{gpui_keystrokes, parse_menu_lines, MenuItemSpec, MenuSpec};

    #[test]
    fn menu_lines_parse_into_menus() {
        let lines = [
            "menu\tFile",
            "item\tSave as PDF…\texport\tprimary-e",
            "separator",
            "item\tSettings…\tgo_settings\t",
        ]
        .map(String::from);
        assert_eq!(
            parse_menu_lines(&lines).unwrap(),
            vec![MenuSpec {
                name: "File".into(),
                items: vec![
                    MenuItemSpec::Command {
                        label: "Save as PDF…".into(),
                        id: "export".into(),
                        shortcut: Some("primary-e".into())
                    },
                    MenuItemSpec::Separator,
                    MenuItemSpec::Command {
                        label: "Settings…".into(),
                        id: "go_settings".into(),
                        shortcut: None
                    },
                ]
            }]
        );
    }

    #[test]
    fn items_need_a_menu_and_valid_fields() {
        assert!(parse_menu_lines(&["item\tX\tx\t".into()]).is_err());
        assert!(parse_menu_lines(&["menu\tFile".into(), "item\t\tx\t".into()]).is_err());
        assert!(parse_menu_lines(&["bogus".into()]).is_err());
    }

    #[test]
    fn primary_means_the_platform_modifier() {
        assert_eq!(gpui_keystrokes("primary-shift-z"), "secondary-shift-z");
    }
}

#[cfg(feature = "real-gpui")]
fn native_editing_shortcut(keystroke: &gpui::Keystroke) -> bool {
    (keystroke.modifiers.platform || keystroke.modifiers.control)
        && !keystroke.modifiers.alt
        && matches!(keystroke.key.as_str(), "a" | "c" | "v" | "x" | "y" | "z")
}

#[cfg(all(test, feature = "real-gpui"))]
mod command_tests {
    use super::{native_editing_shortcut, CommandBinding};

    #[test]
    fn primary_shortcuts_use_gpui_platform_matching() {
        let command = CommandBinding::new("refresh".to_string(), "primary-r".to_string())
            .expect("valid command");
        let matching = zed_gpui::Keystroke::parse("secondary-r").expect("valid keystroke");
        let unmodified = zed_gpui::Keystroke::parse("r").expect("valid keystroke");

        assert!(command.matches(&matching));
        assert!(!command.matches(&unmodified));
        assert!(!command.plain_key);
    }

    #[test]
    fn plain_key_shortcuts_match_only_their_exact_modifiers() {
        let rotate =
            CommandBinding::new("rotate".to_string(), "r".to_string()).expect("valid command");
        let extend = CommandBinding::new("extend".to_string(), "shift-down".to_string())
            .expect("valid command");

        assert!(rotate.plain_key);
        assert!(rotate.matches(&zed_gpui::Keystroke::parse("r").unwrap()));
        assert!(!rotate.matches(&zed_gpui::Keystroke::parse("secondary-r").unwrap()));
        assert!(extend.matches(&zed_gpui::Keystroke::parse("shift-down").unwrap()));
        assert!(!extend.matches(&zed_gpui::Keystroke::parse("down").unwrap()));
    }

    #[test]
    fn native_editing_shortcuts_are_reserved_while_an_input_is_focused() {
        let select_all = zed_gpui::Keystroke::parse("ctrl-a").expect("valid keystroke");
        let refresh = zed_gpui::Keystroke::parse("ctrl-r").expect("valid keystroke");

        assert!(native_editing_shortcut(&select_all));
        assert!(!native_editing_shortcut(&refresh));
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) struct WindowState {
    tree: Mutex<ElementNode>,
    /// The sequence of the last event the view had handled when it rendered `tree`.
    acknowledged_events: std::sync::atomic::AtomicU64,
    /// The window's tree generation `tree` is (a dialog's content: of the window's tree it
    /// is part of), written with `tree` under its lock: what a frame drawing it drew.
    tree_generation: std::sync::atomic::AtomicU64,
    /// Absolute pre-order tree position of `tree`'s root (0 for a window root, or the
    /// `:ui_dialog_content` node's position for a dialog root), written with `tree`.
    tree_base: std::sync::atomic::AtomicUsize,
    commands: Vec<CommandBinding>,
    requested_generation: std::sync::atomic::AtomicU64,
    rendered_generation: std::sync::atomic::AtomicU64,
    scheduled_frame_generation: std::sync::atomic::AtomicU64,
    completed_frame_generation: std::sync::atomic::AtomicU64,
    frame_waiters: Mutex<Vec<(u64, WindowCommandReply)>>,
    next_frame_waiters: Mutex<Vec<(u64, WindowCommandReply)>>,
    /// The decorations the floating window was last sized for (none when it opens: the
    /// requested size is the content's), and the window size a resize for new ones asked
    /// for: until the window has it, frames have the wrong size and complete no frame waits.
    decorations: Mutex<gpui::Edges<gpui::Pixels>>,
    fit_target: Arc<Mutex<Option<gpui::Size<gpui::Pixels>>>>,
    /// Esc nothing else handles, and a click where nothing takes the focus, let go of the
    /// keyboard focus (`release_focus` in the window's spec; on unless turned off).
    release_focus: bool,
}

#[cfg(feature = "real-gpui")]
impl WindowState {
    pub(crate) fn new(tree: ElementNode, commands: Vec<CommandBinding>) -> Self {
        Self {
            tree: Mutex::new(tree),
            acknowledged_events: std::sync::atomic::AtomicU64::new(0),
            tree_generation: std::sync::atomic::AtomicU64::new(1),
            tree_base: std::sync::atomic::AtomicUsize::new(0),
            commands,
            requested_generation: std::sync::atomic::AtomicU64::new(1),
            rendered_generation: std::sync::atomic::AtomicU64::new(0),
            scheduled_frame_generation: std::sync::atomic::AtomicU64::new(0),
            completed_frame_generation: std::sync::atomic::AtomicU64::new(0),
            frame_waiters: Mutex::new(Vec::new()),
            next_frame_waiters: Mutex::new(Vec::new()),
            decorations: Mutex::default(),
            fit_target: Arc::default(),
            release_focus: true,
        }
    }

    pub(crate) fn with_release_focus(mut self, release_focus: bool) -> Self {
        self.release_focus = release_focus;
        self
    }

    /// Whether a frame of the window is waited for (`await_frame`, `await_frame_after`,
    /// the clock's frames): `crate::covered` draws it meanwhile where the system doesn't.
    #[cfg(any(target_os = "macos", all(target_os = "linux", feature = "desktop")))]
    pub(crate) fn awaits_frame(&self) -> bool {
        [&self.frame_waiters, &self.next_frame_waiters]
            .iter()
            .any(|waiters| waiters.lock().is_ok_and(|waiters| !waiters.is_empty()))
    }

    /// Takes the view's latest tree, rendered after it handled the events up to
    /// `acknowledged_events`, as the window's next generation: returns it (None when the
    /// tree's lock is poisoned).
    pub(crate) fn replace_tree(&self, tree: ElementNode, acknowledged_events: u64) -> Option<u64> {
        use std::sync::atomic::Ordering;

        let mut current = self.tree.lock().ok()?;
        let generation = self.requested_generation.fetch_add(1, Ordering::AcqRel) + 1;
        *current = tree;
        self.acknowledged_events
            .store(acknowledged_events, Ordering::Release);
        self.tree_generation.store(generation, Ordering::Release);
        Some(generation)
    }

    /// Takes `tree`, part of the window's tree of `generation` (a dialog's content), at
    /// absolute tree position `tree_base`.
    #[cfg(feature = "components")]
    pub(crate) fn set_tree(
        &self,
        tree: ElementNode,
        acknowledged_events: u64,
        generation: u64,
        tree_base: usize,
    ) -> bool {
        use std::sync::atomic::Ordering;

        let Ok(mut current) = self.tree.lock() else {
            return false;
        };
        *current = tree;
        self.acknowledged_events
            .store(acknowledged_events, Ordering::Release);
        self.tree_generation.store(generation, Ordering::Release);
        self.tree_base.store(tree_base, Ordering::Release);
        true
    }

    /// The latest tree, the sequence of the last event its view had handled, its
    /// generation and its absolute root position in the window's tree.
    pub(crate) fn tree(&self) -> (ElementNode, u64, u64, usize) {
        use std::sync::atomic::Ordering;

        match self.tree.lock() {
            Ok(tree) => (
                tree.clone(),
                self.acknowledged_events(),
                self.tree_generation(),
                self.tree_base.load(Ordering::Acquire),
            ),
            Err(_) => (ElementNode::empty_root(), 0, 0, 0),
        }
    }

    /// The generation of the latest tree.
    pub(crate) fn tree_generation(&self) -> u64 {
        self.tree_generation
            .load(std::sync::atomic::Ordering::Acquire)
    }

    /// The sequence of the last event the view had handled when it rendered the tree.
    pub(crate) fn acknowledged_events(&self) -> u64 {
        self.acknowledged_events
            .load(std::sync::atomic::Ordering::Acquire)
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) type SharedWindow = Arc<WindowState>;

#[cfg(all(feature = "real-gpui", feature = "components"))]
type DialogKeyHandler = Arc<dyn Fn(&gpui::KeyDownEvent, &mut gpui::Window, &mut gpui::App)>;

#[cfg(feature = "real-gpui")]
pub(crate) struct ElixirRoot {
    pub(crate) window_state: SharedWindow,
    pub(crate) runtime: SharedRuntime,
    pub(crate) window_id: u64,
    inspect_layer: u64,
    id_namespace: String,
    input_entities: HashMap<String, gpui::Entity<NativeTextInput>>,
    tracked_input_ids: HashSet<String>,
    #[cfg(feature = "components")]
    pub(crate) components: crate::element::component_registry::ComponentRegistry,
    command_subscription: Option<gpui::Subscription>,
    priority_subscription: Option<gpui::Subscription>,
    tab_subscription: Option<gpui::Subscription>,
    activation_subscription: Option<gpui::Subscription>,
    appearance_subscription: Option<gpui::Subscription>,
    state_subscriptions: Vec<gpui::Subscription>,
    focus_window: bool,
    blur_window: bool,
    appearance_window: bool,
    /// Whether the root view hears the window's state change (`:state`).
    state_window: bool,
    /// The window's state as last reported (or seen first).
    reported_state: Option<crate::window_state::WindowState>,
    observe_commands: bool,
    #[cfg(feature = "components")]
    render_dialog_layer: bool,
    #[cfg(feature = "components")]
    dialog_focus: Option<gpui::FocusHandle>,
    #[cfg(feature = "components")]
    dialog_key_handler: Option<DialogKeyHandler>,
    /// The in-window menu bar (Windows and Linux; macOS uses the system menu bar).
    #[cfg(feature = "components")]
    pub(crate) menu_bar: Option<gpui::Entity<gpui_component::menu::AppMenuBar>>,
}

#[cfg(feature = "real-gpui")]
impl ElixirRoot {
    pub(crate) fn new(
        window_state: SharedWindow,
        runtime: SharedRuntime,
        window_id: u64,
        focus_window: bool,
        blur_window: bool,
        appearance_window: bool,
    ) -> Self {
        Self {
            window_state,
            runtime,
            window_id,
            inspect_layer: crate::inspect::CONTENT_LAYER,
            id_namespace: "root".to_string(),
            input_entities: HashMap::new(),
            tracked_input_ids: HashSet::new(),
            #[cfg(feature = "components")]
            components: crate::element::component_registry::ComponentRegistry::default(),
            command_subscription: None,
            priority_subscription: None,
            tab_subscription: None,
            activation_subscription: None,
            appearance_subscription: None,
            state_subscriptions: Vec::new(),
            focus_window,
            blur_window,
            appearance_window,
            state_window: false,
            reported_state: None,
            observe_commands: true,
            #[cfg(feature = "components")]
            render_dialog_layer: true,
            #[cfg(feature = "components")]
            dialog_focus: None,
            #[cfg(feature = "components")]
            dialog_key_handler: None,
            #[cfg(feature = "components")]
            menu_bar: None,
        }
    }

    /// Has the root view hear the window's state change (`:state`).
    pub(crate) fn reporting_state(mut self, report: bool) -> Self {
        self.state_window = report;
        self
    }

    /// Watches the window's state: GPUI reports a change of its size, place or scale (as
    /// maximizing, fullscreen and a DPI change make) through its bounds and minimizing
    /// through its activation; the inspector checks again after it changes the state or
    /// reads it (`report_window_state`).
    fn observe_window_state(&mut self, window: &mut gpui::Window, cx: &mut gpui::Context<Self>) {
        if !self.state_window || !self.state_subscriptions.is_empty() {
            return;
        }
        self.reported_state = Some(crate::window_state::state(window, cx));
        self.state_subscriptions = vec![
            cx.observe_window_bounds(window, |root, window, cx| {
                root.report_window_state(window, cx)
            }),
            cx.observe_window_activation(window, |root, window, cx| {
                root.report_window_state(window, cx)
            }),
        ];
    }

    /// Tells the root view the window's state when it changed since it was last told.
    pub(crate) fn report_window_state(&mut self, window: &gpui::Window, cx: &gpui::App) {
        if !self.state_window {
            return;
        }
        let state = crate::window_state::state(window, cx);
        if self.reported_state.replace(state) == Some(state) {
            return;
        }
        let _ = push_event(
            &self.runtime,
            NativeEvent::WindowState {
                window_id: self.window_id,
                minimized: state.minimized,
                maximized: state.maximized,
                fullscreen: state.fullscreen,
                display: state.display,
                scale: state.scale as f64,
            },
        );
    }

    #[cfg(feature = "components")]
    pub(crate) fn new_dialog(
        window_state: SharedWindow,
        runtime: SharedRuntime,
        window_id: u64,
        focus: gpui::FocusHandle,
        key_handler: DialogKeyHandler,
        inspect_layer: u64,
        id_namespace: String,
    ) -> Self {
        let mut root = Self::new(window_state, runtime, window_id, false, false, false);
        root.inspect_layer = inspect_layer;
        root.id_namespace = id_namespace;
        root.render_dialog_layer = false;
        root.observe_commands = false;
        root.dialog_focus = Some(focus);
        root.dialog_key_handler = Some(key_handler);
        root
    }

    /// The inspector layer this root records into: `CONTENT_LAYER` (0) or its dialog layer.
    fn inspect_layer(&self) -> u64 {
        self.inspect_layer
    }

    fn is_dialog(&self) -> bool {
        self.inspect_layer != crate::inspect::CONTENT_LAYER
    }

    fn retain_inputs(&mut self, active_input_ids: &HashSet<String>) {
        let mut removed = Vec::new();
        self.input_entities.retain(|input_id, _entity| {
            let keep = active_input_ids.contains(input_id);
            if !keep {
                removed.push(input_id.clone());
            }
            keep
        });
        for input_id in &self.tracked_input_ids {
            if !active_input_ids.contains(input_id) {
                removed.push(input_id.clone());
            }
        }
        self.tracked_input_ids = active_input_ids.clone();
        if !removed.is_empty() {
            if let Ok(mut input_values) = self.runtime.input_values.lock() {
                for input_id in removed {
                    input_values.remove(&input_id);
                }
            }
        }
    }

    fn observe_window_activation(
        &mut self,
        window: &mut gpui::Window,
        cx: &mut gpui::Context<Self>,
    ) {
        if self.activation_subscription.is_some() || (!self.focus_window && !self.blur_window) {
            return;
        }

        let runtime = self.runtime.clone();
        let window_id = self.window_id;
        let focus_window = self.focus_window;
        let blur_window = self.blur_window;
        self.activation_subscription = Some(cx.observe_window_activation(
            window,
            move |_root, window, _cx| {
                let focused = window.is_window_active();
                if (focused && focus_window) || (!focused && blur_window) {
                    let _ = push_event(&runtime, NativeEvent::WindowFocus { focused, window_id });
                }
            },
        ));
    }

    /// Reports the operating system's light/dark appearance once and then on every change.
    fn observe_window_appearance(
        &mut self,
        window: &mut gpui::Window,
        cx: &mut gpui::Context<Self>,
    ) {
        if !self.appearance_window || self.appearance_subscription.is_some() {
            return;
        }

        let runtime = self.runtime.clone();
        let window_id = self.window_id;
        let report = move |window: &gpui::Window| {
            let dark = matches!(
                window.appearance(),
                gpui::WindowAppearance::Dark | gpui::WindowAppearance::VibrantDark
            );
            let _ = push_event(&runtime, NativeEvent::WindowAppearance { dark, window_id });
        };
        report(window);
        self.appearance_subscription =
            Some(cx.observe_window_appearance(window, move |_root, window, _cx| report(window)));
    }

    pub(crate) fn editable_input_focused(&self, window: &gpui::Window, cx: &gpui::App) -> bool {
        let primitive_input_focused = text_input_focused(&self.input_entities, window, cx);

        #[cfg(feature = "components")]
        let component_input_focused = self.components.editable_input_focused(window, cx);
        #[cfg(not(feature = "components"))]
        let component_input_focused = false;

        primitive_input_focused || component_input_focused
    }

    /// Tab and Shift+Tab move keyboard focus through the window's tab stops. A focused
    /// element takes them through gpui-component's `Root` bindings; with nothing focused
    /// (a new window, or after a mouse click let go of a button) the keystroke reaches no
    /// binding, so the first (or last) tab stop takes the focus here.
    ///
    /// Esc that nothing in the window handled (no tooltip hid, no control's key handler or
    /// binding took it, no window shortcut ran for it) lets go of the keyboard focus, so
    /// the window's own plain-key shortcuts (Space, Enter) reach it again, unless the
    /// window's `release_focus` is off.
    fn observe_tab_traversal(&mut self, window: &gpui::Window, cx: &mut gpui::Context<Self>) {
        if !self.observe_commands || self.tab_subscription.is_some() {
            return;
        }

        let expected_window = window.window_handle();
        let release_focus = self.window_state.release_focus;
        let commands = self.window_state.commands.clone();
        self.tab_subscription = Some(cx.observe_keystrokes(move |_root, event, window, cx| {
            let keystroke = &event.keystroke;
            let modifiers = &keystroke.modifiers;
            if window.window_handle() != expected_window {
                return;
            }
            if release_focus
                && keystroke.key == "escape"
                && !modifiers.modified()
                && event.action.is_none()
                && window.focused(cx).is_some()
                && !commands.iter().any(|command| command.matches(keystroke))
            {
                window.blur(cx);
                return;
            }
            if keystroke.key != "tab"
                || modifiers.control
                || modifiers.alt
                || modifiers.platform
                || event.action.is_some()
                || window.focused(cx).is_some()
            {
                return;
            }
            if modifiers.shift {
                window.focus_prev(cx);
            } else {
                window.focus_next(cx);
            }
        }));
    }

    /// Before anything else sees a key: Esc with a `title` tooltip showing in the window
    /// only hides it (the WAI-ARIA tooltip pattern), so the focused control, the window's
    /// shortcuts and focus release see the next Esc. Then window commands with
    /// `priority: :window` run: a focused button, link or radio doesn't take Space / Enter
    /// from them. They still leave a focused text field its typing (and its editing
    /// chords), and keys to an open dialog.
    fn observe_priority_commands(&mut self, window: &gpui::Window, cx: &mut gpui::Context<Self>) {
        if !self.observe_commands || self.priority_subscription.is_some() {
            return;
        }
        let commands = self
            .window_state
            .commands
            .iter()
            .filter(|command| command.window_priority)
            .cloned()
            .collect::<Vec<_>>();

        let expected_window = window.window_handle();
        let root = cx.weak_entity();
        let runtime = self.runtime.clone();
        let window_id = self.window_id;
        self.priority_subscription = Some(cx.intercept_keystrokes(move |event, window, cx| {
            if window.window_handle() != expected_window {
                return;
            }
            if event.keystroke.key == "escape"
                && !event.keystroke.modifiers.modified()
                && runtime.tooltips.dismiss_window(window_id)
            {
                window.refresh();
                cx.stop_propagation();
                return;
            }
            let Some(command) = commands
                .iter()
                .find(|command| command.matches(&event.keystroke))
            else {
                return;
            };
            let editing = root
                .upgrade()
                .is_some_and(|root| root.read(cx).editable_input_focused(window, cx));
            let typed = if command.plain_key {
                editing || in_context(event, crate::element::TEXT_SURFACE_CONTEXT)
            } else {
                editing && native_editing_shortcut(&event.keystroke)
            };
            if typed || dialog_open(window, cx) {
                return;
            }
            // Held down with `repeat: false`: the key is still the command's (the focused
            // control doesn't get it), but it runs once per press.
            if !event.is_held || command.repeat {
                let _ = push_event(
                    &runtime,
                    NativeEvent::Command {
                        window_id,
                        event: command.id.clone(),
                        repeat: event.is_held,
                    },
                );
            }
            cx.stop_propagation();
        }));
    }

    fn observe_commands(&mut self, window: &gpui::Window, cx: &mut gpui::Context<Self>) {
        if !self.observe_commands
            || self.command_subscription.is_some()
            || self.window_state.commands.is_empty()
        {
            return;
        }

        let expected_window = window.window_handle();
        let commands = self.window_state.commands.clone();
        let runtime = self.runtime.clone();
        let window_id = self.window_id;
        self.command_subscription = Some(cx.observe_keystrokes(move |root, event, window, cx| {
            if window.window_handle() != expected_window {
                return;
            }

            // A menu shortcut already reported its command through MenuCommand. A shortcut
            // whose menus are gone stays in the keymap but reports nothing; the window's
            // own command for the chord still runs.
            if event
                .action
                .as_ref()
                .and_then(|action| action.as_any().downcast_ref::<MenuCommand>())
                .is_some_and(|command| menu_command_installed(cx, &command.id))
            {
                return;
            }

            let Some(command) = commands
                .iter()
                .find(|command| command.matches(&event.keystroke))
            else {
                return;
            };

            // Plain keys belong to whatever control handled them first: a focused
            // editor types them and a focused menu or list binds them to actions.
            // Enter and Space activate a focused button (it handles them on key down,
            // which leaves no action behind). Escape leaves a text field's task, so it
            // isn't the editor's to keep.
            let key = event.keystroke.key.as_str();
            let reserved = if command.plain_key && key == "escape" {
                event.action.is_some()
            } else if command.plain_key {
                event.action.is_some()
                    || root.editable_input_focused(window, cx)
                    || in_context(event, crate::element::TEXT_SURFACE_CONTEXT)
                    // Enter answers an open dialog, or nothing, never the page behind it.
                    || (key == "enter" && dialog_open(window, cx))
                    || (matches!(key, "enter" | "space")
                        // Where the key went: opening a select moves the focus.
                        && in_context(event, crate::element::ACTIVATABLE_CONTEXT))
            } else {
                native_editing_shortcut(&event.keystroke) && root.editable_input_focused(window, cx)
            };

            if !reserved && (!event.is_held || command.repeat) {
                let _ = push_event(
                    &runtime,
                    NativeEvent::Command {
                        window_id,
                        event: command.id.clone(),
                        repeat: event.is_held,
                    },
                );
            }
        }));
    }
}

/// Whether the key went to an element in the key context `context`.
#[cfg(feature = "real-gpui")]
fn in_context(event: &gpui::KeystrokeEvent, context: &str) -> bool {
    event
        .context_stack
        .iter()
        .any(|entered| entered.contains(context))
}

/// Whether one of the primitive text inputs `inputs` has the focus.
#[cfg(feature = "real-gpui")]
pub(crate) fn text_input_focused(
    inputs: &HashMap<String, gpui::Entity<NativeTextInput>>,
    window: &gpui::Window,
    cx: &gpui::App,
) -> bool {
    use gpui::Focusable;

    inputs
        .values()
        .any(|input| input.read(cx).focus_handle(cx).is_focused(window))
}

/// Whether a dialog (`UI.Overlay.dialog`) is open over the window.
#[cfg(all(feature = "real-gpui", feature = "components"))]
fn dialog_open(window: &mut gpui::Window, cx: &mut gpui::App) -> bool {
    use gpui_component::WindowExt;
    window.has_active_dialog(cx)
}

#[cfg(all(feature = "real-gpui", not(feature = "components")))]
fn dialog_open(_window: &mut gpui::Window, _cx: &mut gpui::App) -> bool {
    false
}

#[cfg(feature = "real-gpui")]
impl Drop for ElixirRoot {
    fn drop(&mut self) {
        self.retain_inputs(&HashSet::new());
        // A dialog's content root goes with the dialog: its layout is off screen.
        if self.is_dialog() {
            self.runtime
                .inspector
                .forget_layer(self.window_id, self.inspect_layer);
        } else {
            self.runtime.frame_times.forget(self.window_id);
            crate::stream::window_closed(&self.runtime, self.window_id);
        }
    }
}

#[cfg(feature = "real-gpui")]
impl gpui::Render for ElixirRoot {
    fn render(
        &mut self,
        _window: &mut gpui::Window,
        cx: &mut gpui::Context<Self>,
    ) -> impl gpui::IntoElement {
        let frame_started = std::time::Instant::now();
        self.observe_commands(_window, cx);
        self.observe_priority_commands(_window, cx);
        self.observe_tab_traversal(_window, cx);
        self.observe_window_activation(_window, cx);
        self.observe_window_appearance(_window, cx);
        self.observe_window_state(_window, cx);
        scale_rem_size(self.runtime.ui_scale(), _window, cx);

        let (tree, acknowledged_events, generation, tree_base) = self.window_state.tree();
        // Dialog-layer roots paint inside the main root's frame.
        #[cfg(feature = "components")]
        let owns_bounds_frame = self.render_dialog_layer;
        #[cfg(not(feature = "components"))]
        let owns_bounds_frame = true;
        if owns_bounds_frame {
            if let Ok(mut bounds) = self.runtime.element_bounds.lock() {
                bounds.begin_frame(self.window_id);
            }
        }
        let mut active_input_ids = HashSet::new();
        #[cfg(feature = "components")]
        self.components.begin_render();
        let layer = self.inspect_layer();
        if !self.is_dialog() {
            crate::stream::window_draw_started(&self.runtime, self.window_id, _window);
        }
        let element = crate::inspect::in_layer(layer, generation, || {
            tree.render(&mut ElementRenderContext {
                runtime: self.runtime.clone(),
                window_id: self.window_id,
                acknowledged_events,
                next_element_id: 0,
                tree_index: tree_base,
                id_namespace: self.id_namespace.clone(),
                active_input_ids: &mut active_input_ids,
                input_entities: &mut self.input_entities,
                #[cfg(feature = "components")]
                components: &mut self.components,
                window: _window,
                cx,
                radio_group: None,
                scroll_reveal: None,
                said: None,
                #[cfg(feature = "components")]
                item_clicks: None,
            })
        });
        self.retain_inputs(&active_input_ids);
        #[cfg(feature = "components")]
        self.components.finish_render(_window, cx);

        #[cfg(feature = "components")]
        let element = match &self.menu_bar {
            Some(menu_bar) => {
                use gpui::{IntoElement, ParentElement, Styled};

                gpui::div()
                    .size_full()
                    .flex()
                    .flex_col()
                    .child(gpui::div().flex_none().child(menu_bar.clone()))
                    .child(gpui::div().relative().flex_1().min_h_0().child(element))
                    .into_any_element()
            }
            None => element,
        };

        #[cfg(feature = "components")]
        if self.render_dialog_layer {
            use gpui::{IntoElement, ParentElement, Styled};

            let element = gpui::div()
                .relative()
                .size_full()
                .child(element)
                .children(gpui_component::Root::render_dialog_layer(_window, cx))
                .into_any_element();
            return acknowledge_frame(element, self, _window, frame_started, generation);
        }

        #[cfg(feature = "components")]
        if let (Some(focus), Some(key_handler)) =
            (self.dialog_focus.clone(), self.dialog_key_handler.clone())
        {
            use gpui::{InteractiveElement, IntoElement, ParentElement};

            let element = gpui::div()
                .id("gpui-elixir-dialog-content")
                // A Tab stop, so the dialog's focus trap holds even when it has no control
                // to Tab to; the inspector reads it as the dialog having focus.
                .track_focus(&focus.tab_stop(true))
                .on_key_down(move |event, window, cx| key_handler(event, window, cx))
                .child(element)
                .into_any_element();
            return acknowledge_frame(element, self, _window, frame_started, generation);
        }

        acknowledge_frame(element, self, _window, frame_started, generation)
    }
}

/// Text a template gives no size (and anything measured in rems) grows with the display's
/// UI scale too: the window's rem is its usual size (gpui-component's theme font size, or
/// gpui's 16 px) times the scale.
#[cfg(feature = "real-gpui")]
fn scale_rem_size(scale: f32, window: &mut gpui::Window, cx: &gpui::App) {
    #[cfg(feature = "components")]
    let theme_size = cx
        .try_global::<gpui_component::Theme>()
        .map(|theme| theme.font_size);
    #[cfg(not(feature = "components"))]
    let theme_size = {
        let _ = cx;
        None
    };
    window.set_rem_size(theme_size.unwrap_or(gpui::px(16.)) * scale);
}

#[cfg(feature = "real-gpui")]
/// Completes `element`, the root's content drawn from its tree of `generation`: the
/// inspector's frame bracket around it, the frame barrier, focus release.
fn acknowledge_frame(
    element: gpui::AnyElement,
    root: &ElixirRoot,
    window: &gpui::Window,
    frame_started: std::time::Instant,
    generation: u64,
) -> gpui::AnyElement {
    use gpui::{IntoElement, ParentElement, Styled};
    use std::sync::atomic::Ordering;

    let element = crate::inspect::frame_bracket(
        element,
        root.runtime.clone(),
        root.window_id,
        root.inspect_layer(),
        generation,
    );
    let window_state = root.window_state.clone();
    let content_root = !root.is_dialog();
    let release_focus = content_root && window_state.release_focus;
    let barrier = gpui::canvas(
        move |_bounds, window, cx| {
            if content_root && !fit_decorations(window, &window_state, cx) {
                return;
            }
            let generation = window_state.requested_generation.load(Ordering::Acquire);
            let frame_generation = window_state
                .scheduled_frame_generation
                .fetch_add(1, Ordering::AcqRel)
                + 1;
            let window_state = window_state.clone();
            window.on_next_frame(move |_window, _cx| {
                complete_frame(&window_state, generation, frame_generation)
            });
        },
        move |_bounds, _prepaint, window, _cx| {
            // A click where nothing takes the focus (nothing focusable under it: each
            // focusable element takes the focus on mouse down and says so with
            // `prevent_default`) lets go of the keyboard focus. Registered before the
            // content paints, so it runs after the content's own handlers.
            if release_focus {
                window.on_mouse_event(|event: &gpui::MouseDownEvent, phase, window, cx| {
                    if phase == gpui::DispatchPhase::Bubble
                        && event.button == gpui::MouseButton::Left
                        && !window.default_prevented()
                        && window.focused(cx).is_some()
                    {
                        window.blur(cx);
                    }
                });
            }
        },
    )
    .absolute()
    .size_full();

    // A window's content root is sized in pixels: everything inside (a menu bar, the
    // content below it) sizes against it. A dialog's content root fills what its dialog
    // gives it.
    let root_div = gpui::div().relative();
    let root_div = if root.is_dialog() {
        root_div.size_full()
    } else {
        let size = content_bounds(window).size;
        root_div.w(size.width).h(size.height)
    };

    // Painted after the content: the frame's build-and-paint time (`GPUI.Inspector.perf`),
    // for a window's content root (a dialog's content is part of its window's frame).
    let timer = content_root.then(|| {
        let runtime = root.runtime.clone();
        let window_id = root.window_id;
        gpui::canvas(
            |_bounds, _window, _cx| {},
            move |_bounds, _prepaint, _window, _cx| {
                runtime
                    .frame_times
                    .record(window_id, frame_started.elapsed())
            },
        )
        .absolute()
        .size_0()
    });

    // The window's latest one-off announcement, outside the app's tree.
    let announcement = content_root
        .then(|| root.runtime.announcements.node(root.window_id))
        .flatten();

    root_div
        .child(barrier)
        .child(element)
        .children(timer)
        .children(announcement)
        .into_any_element()
}

/// Where a window's content (its root view) is in the window, in points: all of it, but
/// for the client-side decorations gpui-component's `Root` draws around the content when
/// the window system leaves them to the app (Wayland without server decorations): a
/// shadow (the window's client inset) and a frame inside it, on each side not tiled.
/// The inspector's positions, input and captures are the content's.
#[cfg(feature = "real-gpui")]
pub(crate) fn content_bounds(window: &gpui::Window) -> gpui::Bounds<gpui::Pixels> {
    let viewport = window.viewport_size();
    let insets = decoration_insets(window);
    gpui::Bounds {
        origin: gpui::point(insets.left, insets.top),
        size: gpui::size(
            viewport.width - insets.left - insets.right,
            viewport.height - insets.top - insets.bottom,
        ),
    }
}

/// `window_border`'s frame inside its shadow (gpui-component's `BORDER_SIZE`).
#[cfg(feature = "components")]
const DECORATION_FRAME: gpui::Pixels = gpui::px(1.0);

#[cfg(feature = "components")]
fn decoration_insets(window: &gpui::Window) -> gpui::Edges<gpui::Pixels> {
    let gpui::Decorations::Client { tiling } = window.window_decorations() else {
        return gpui::Edges::default();
    };
    // The shadow on each side not tiled; it counts the client inset before the first
    // frame sets it, so this holds for the frame being laid out too.
    let shadow = gpui_component::window_paddings(window);
    let side = |tiled: bool, shadow: gpui::Pixels| {
        if tiled {
            gpui::px(0.0)
        } else {
            shadow + DECORATION_FRAME
        }
    };
    gpui::Edges {
        top: side(tiling.top, shadow.top),
        right: side(tiling.right, shadow.right),
        bottom: side(tiling.bottom, shadow.bottom),
        left: side(tiling.left, shadow.left),
    }
}

/// Without gpui-component the app draws no decorations: the content is the window.
#[cfg(all(feature = "real-gpui", not(feature = "components")))]
fn decoration_insets(_window: &gpui::Window) -> gpui::Edges<gpui::Pixels> {
    gpui::Edges::default()
}

/// The window size that gives `window` content of `size`: `size` plus its decorations.
#[cfg(feature = "real-gpui")]
fn window_size_for_content(
    window: &gpui::Window,
    size: gpui::Size<gpui::Pixels>,
) -> gpui::Size<gpui::Pixels> {
    size + window.viewport_size() - content_bounds(window).size
}

/// How long frames wait for a resize to fit decorations before going on at whatever size
/// the window system gave (one that refuses or clamps the size never confirms it).
#[cfg(feature = "real-gpui")]
const FIT_TIMEOUT: std::time::Duration = std::time::Duration::from_millis(500);

/// Keeps a floating window's content the size it was given (when opened, the requested
/// size) when the app starts or stops drawing decorations around it: on Wayland the
/// compositor settles them only after the window exists, after its first frame. False
/// while the window is the wrong size: a resize for them is still landing (on Wayland on
/// the next turn of the event loop, on X11 when the server's configure notify arrives).
#[cfg(feature = "real-gpui")]
fn fit_decorations(
    window: &mut gpui::Window,
    window_state: &SharedWindow,
    cx: &mut gpui::App,
) -> bool {
    let Ok(mut target) = window_state.fit_target.lock() else {
        return true;
    };
    match *target {
        Some(size) if !same_size(window.viewport_size(), size) => return false,
        Some(_) => *target = None,
        None => {}
    }
    drop(target);

    // A maximized, fullscreen or tiled window's size is the window system's.
    let tiled = matches!(
        window.window_decorations(),
        gpui::Decorations::Client { tiling } if tiling.is_tiled()
    );
    let floating = !(tiled || window.is_maximized() || window.is_fullscreen());
    let Ok(mut sized_for) = window_state.decorations.lock() else {
        return true;
    };
    let fit = decoration_fit(
        floating,
        window.viewport_size(),
        *sized_for,
        decoration_insets(window),
    );
    *sized_for = fit.sized_for;
    drop(sized_for);
    let Some(size) = fit.resize else {
        return true;
    };

    window.resize(size);
    *window_state
        .fit_target
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(size);
    let fit_target = window_state.fit_target.clone();
    let executor = cx.background_executor().clone();
    window
        .spawn(cx, async move |cx| {
            executor.timer(FIT_TIMEOUT).await;
            let mut target = fit_target
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if *target == Some(size) {
                *target = None;
                drop(target);
                cx.update(|window, _cx| window.refresh()).ok();
            }
        })
        .detach();
    false
}

/// Window sizes equal but for rounding to device pixels.
#[cfg(feature = "real-gpui")]
fn same_size(a: gpui::Size<gpui::Pixels>, b: gpui::Size<gpui::Pixels>) -> bool {
    (a.width - b.width).abs() < gpui::px(1.0) && (a.height - b.height).abs() < gpui::px(1.0)
}

/// What a frame does about the decorations around the content: the decorations the
/// window is now sized for, and the size to resize it to, if any.
#[cfg(feature = "real-gpui")]
#[derive(Debug, PartialEq)]
struct DecorationFit {
    sized_for: gpui::Edges<gpui::Pixels>,
    resize: Option<gpui::Size<gpui::Pixels>>,
}

/// A floating window whose decorations changed from `sized_for` to `insets` grows (or
/// shrinks) by the difference, so its content keeps its size. A tiled, maximized or
/// fullscreen window is sized by the window system and its tiled sides have no
/// decorations: it neither resizes nor changes what it is sized for, so going back to
/// floating (where the window system restores the floating size) changes nothing either.
#[cfg(feature = "real-gpui")]
fn decoration_fit(
    floating: bool,
    viewport: gpui::Size<gpui::Pixels>,
    sized_for: gpui::Edges<gpui::Pixels>,
    insets: gpui::Edges<gpui::Pixels>,
) -> DecorationFit {
    if !floating || sized_for == insets {
        return DecorationFit {
            sized_for,
            resize: None,
        };
    }
    let resize = gpui::size(
        viewport.width + insets.left - sized_for.left + insets.right - sized_for.right,
        viewport.height + insets.top - sized_for.top + insets.bottom - sized_for.bottom,
    );
    DecorationFit {
        sized_for: insets,
        resize: Some(resize),
    }
}

#[cfg(feature = "real-gpui")]
fn complete_frame(window_state: &SharedWindow, generation: u64, frame_generation: u64) {
    use std::sync::atomic::Ordering;

    window_state
        .rendered_generation
        .fetch_max(generation, Ordering::AcqRel);
    window_state
        .completed_frame_generation
        .fetch_max(frame_generation, Ordering::AcqRel);

    complete_waiters(&window_state.frame_waiters, generation);
    complete_waiters(&window_state.next_frame_waiters, frame_generation);
}

#[cfg(feature = "real-gpui")]
fn complete_waiters(waiters: &Mutex<Vec<(u64, WindowCommandReply)>>, generation: u64) {
    if let Ok(mut waiters) = waiters.lock() {
        let mut pending = Vec::new();
        for (target, reply) in std::mem::take(&mut *waiters) {
            if target <= generation {
                send_reply(reply, Ok(()));
            } else {
                pending.push((target, reply));
            }
        }
        *waiters = pending;
    }
}

#[cfg(feature = "real-gpui")]
fn await_generation(
    completed: &std::sync::atomic::AtomicU64,
    waiters: &Mutex<Vec<(u64, WindowCommandReply)>>,
    target: u64,
    reply: WindowCommandReply,
) {
    use std::sync::atomic::Ordering;

    if completed.load(Ordering::Acquire) >= target {
        send_reply(reply, Ok(()));
        return;
    }

    match waiters.lock() {
        Ok(mut waiters) => {
            if completed.load(Ordering::Acquire) >= target {
                send_reply(reply, Ok(()));
            } else {
                waiters.push((target, reply));
            }
        }
        Err(_error) => send_reply(reply, Err("runtime_lock_failed".to_string())),
    }
}

#[cfg(feature = "real-gpui")]
#[derive(Clone, Copy)]
pub(crate) enum NativeThemeMode {
    Light,
    Dark,
}

#[cfg(feature = "real-gpui")]
pub(crate) enum WindowCommand {
    Open {
        runtime_id: u64,
        title: String,
        window_id: u64,
        width: f32,
        height: f32,
        min_size: Option<(f32, f32)>,
        resizable: bool,
        content_chrome: bool,
        close_request: bool,
        focus: bool,
        blur: bool,
        appearance: bool,
        state_changes: bool,
        window_state: SharedWindow,
        runtime: SharedRuntime,
        reply: WindowCommandReply,
    },
    Update {
        runtime_id: u64,
        window_id: u64,
        tree: Box<ElementNode>,
        acknowledged_events: u64,
        /// Answered with the tree's generation.
        reply: WindowGenerationReply,
    },
    Close {
        runtime_id: u64,
        window_id: u64,
        reply: WindowCommandReply,
    },
    AwaitFrame {
        runtime_id: u64,
        window_id: u64,
        /// How long the frame is waited for.
        timeout: std::time::Duration,
        reply: WindowCommandReply,
    },
    FrameToken {
        runtime_id: u64,
        window_id: u64,
        reply: WindowGenerationReply,
    },
    AwaitFrameAfter {
        runtime_id: u64,
        window_id: u64,
        generation: u64,
        /// How long the frame is waited for.
        timeout: std::time::Duration,
        reply: WindowCommandReply,
    },
    ShutdownRuntime {
        runtime_id: u64,
        reply: Option<WindowCommandReply>,
    },
    /// The VM is halting (`crate::runtime::shutdown_gpui`): closes every window and ends the
    /// application loop. Commands sent after it fail with `gpui_runtime_stopped`.
    Quit,
    SetAppIdentity {
        identifier: String,
        name: String,
        reply: WindowCommandReply,
    },
    /// Makes a decoded icon the application's (`crate::app_icon`).
    SetAppIcon {
        icon: Box<crate::app_icon::AppIcon>,
        reply: WindowCommandReply,
    },
    SetTheme {
        mode: NativeThemeMode,
        /// The application's own colours (`crate::theme_colors`).
        colors: Vec<(String, u32)>,
        overlay_opacity: Option<f64>,
        reply: WindowCommandReply,
    },
    SetFonts {
        fonts: Vec<Vec<u8>>,
        family: Option<String>,
        reply: WindowCommandReply,
    },
    PlatformClosed {
        platform_id: gpui::WindowId,
    },
    /// Brings a window and the app to the front (`activate_window`, `focus`), or asks for
    /// the user's attention without taking focus (`request_window_attention`).
    Activate {
        runtime_id: u64,
        window_id: u64,
        focus: bool,
        reply: WindowCommandReply,
    },
    /// Has screen readers announce `text` once (`announce`, `GPUI.Runtime.announce/4`).
    Announce {
        runtime_id: u64,
        window_id: u64,
        text: String,
        assertive: bool,
        reply: WindowCommandReply,
    },
    /// Shows the system open or save dialog for a window (`prompt_path`); the chosen paths
    /// come back later as a `:change` event named `event` (a list of paths, nil if cancelled).
    PromptPath {
        runtime_id: u64,
        window_id: u64,
        request: PathRequest,
        reply: WindowCommandReply,
    },
    /// Hands a URL or path to the system (`system_open`): `kind` is `url` (its handler
    /// opens it), `path` (its default application opens it) or `reveal` (the file manager
    /// shows it). Headless, the platform hands nothing over.
    SystemOpen {
        kind: String,
        target: String,
        reply: WindowCommandReply,
    },
    /// Installs the application menus (`set_menus` lines) for runtime `runtime_id`: they
    /// stay until menus are set again or that runtime shuts down. No lines remove them.
    SetMenus {
        runtime_id: u64,
        lines: Vec<String>,
        reply: WindowCommandReply,
    },
    /// A menu item was chosen: report its command to the active window.
    MenuAction {
        id: String,
    },
    /// Frees the GPU texture of an image that is no longer installed as a resource.
    DropImage {
        image: std::sync::Arc<gpui::RenderImage>,
    },
    /// Dispatches pointer, key or text input into a window as the platform would
    /// (`GPUI.Inspector`), whether or not the window has focus.
    Inject {
        runtime_id: u64,
        window_id: u64,
        inputs: Vec<crate::inspect::InjectedAction>,
        reply: WindowCommandReply,
    },
    /// Reports a window's place on screen (`GPUI.Inspector`).
    Describe {
        runtime_id: u64,
        window_id: u64,
        reply: std::sync::mpsc::SyncSender<Result<crate::inspect::WindowInfo, String>>,
    },
    /// A window's native handle and whether its last frame was drawn with accessibility on
    /// (`crate::os_accessibility`); with `redraw`, it is asked to draw again first.
    #[cfg(not(target_os = "macos"))]
    OsAccessibilityTarget {
        runtime_id: u64,
        window_id: u64,
        redraw: bool,
        reply: std::sync::mpsc::SyncSender<Result<crate::os_accessibility::Target, String>>,
    },
    /// Reads a window's NSAccessibility tree, or turns accessibility on and asks for a
    /// frame first (`src/os_accessibility_macos.rs`): `ready_after` is the frame generation
    /// the tree is the window's from once it was turned on.
    #[cfg(target_os = "macos")]
    OsAccessibilityStep {
        runtime_id: u64,
        window_id: u64,
        ready_after: Option<u64>,
        reply: std::sync::mpsc::SyncSender<Result<crate::os_accessibility::Step, String>>,
    },
    /// Renders a window's last frame offscreen and reads its pixels (`GPUI.Inspector`).
    Capture {
        runtime_id: u64,
        window_id: u64,
        reply: std::sync::mpsc::SyncSender<Result<crate::inspect::CapturedFrame, String>>,
    },
    /// Pauses, steps, finishes or resumes the animation clock and redraws every window
    /// (`GPUI.Inspector.clock`).
    /// Replies with the clock's state and, unless only asked for it, a receiver per window
    /// of runtime `runtime_id` that completes with the first frame drawn after the change.
    Clock {
        runtime_id: u64,
        request: crate::clock::ClockRequest,
        reply: std::sync::mpsc::SyncSender<Result<crate::clock::ClockChange, String>>,
    },
    /// Fits runtime `runtime_id`'s windows to their minimum size at the display's new UI
    /// scale (`crate::ui_scale::fit_minimum_size`).
    UiScale {
        runtime_id: u64,
        reply: WindowCommandReply,
    },
    /// Changes or reads the app's appearance or clipboard (`crate::environment`).
    Environment(crate::environment::Work),
    /// A streamed image's windows draw again (`crate::stream`).
    StreamRedraw(crate::stream::Redraw),
}

#[cfg(all(feature = "real-gpui", feature = "components"))]
type NativeWindowRoot = gpui_component::Root;

#[cfg(all(feature = "real-gpui", not(feature = "components")))]
type NativeWindowRoot = ElixirRoot;

#[cfg(feature = "real-gpui")]
struct ManagedWindow {
    handle: gpui::WindowHandle<NativeWindowRoot>,
    view: gpui::Entity<ElixirRoot>,
    state: SharedWindow,
    runtime: SharedRuntime,
    /// The minimum size the template gave, in template points.
    min_size: Option<(f32, f32)>,
    /// What the window leaves free of the work area, opening and growing alike.
    allowance: Allowance,
    /// How the UI scale last made the window larger, and its placement still to be made.
    scaling: crate::ui_scale::Scaling,
    /// The title it opened with: the name of its window in the platform's accessibility
    /// tree (`crate::os_accessibility`). macOS reads the window's own tree instead.
    #[cfg(not(target_os = "macos"))]
    title: String,
}

#[cfg(feature = "real-gpui")]
type WindowKey = (u64, u64);

/// Registers application fonts and, with `family`, makes it every window's default.
#[cfg(feature = "real-gpui")]
fn set_application_fonts(
    fonts: Vec<Vec<u8>>,
    family: Option<String>,
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let fonts = fonts.into_iter().map(std::borrow::Cow::Owned).collect();
    cx.text_system()
        .add_fonts(fonts)
        .map_err(|error| error.to_string())?;

    #[cfg(feature = "components")]
    if let Some(family) = family {
        gpui_component::Theme::global_mut(cx).font_family = family.into();
    }
    #[cfg(not(feature = "components"))]
    let _ = family;

    windows.values().try_for_each(|window| {
        window
            .handle
            .update(cx, |_root, native_window, _cx| native_window.refresh())
            .map_err(|error| error.to_string())
    })
}

#[cfg(feature = "real-gpui")]
pub(crate) fn run_gpui(
    mut commands: mpsc::UnboundedReceiver<WindowCommand>,
    command_tx: mpsc::UnboundedSender<WindowCommand>,
    ready: std::sync::mpsc::SyncSender<Result<(), &'static str>>,
) {
    use gpui::App;

    let platform = gpui_platform::current_platform(false);
    crate::inspect::platform_started(platform.compositor_name());
    let platform = if crate::headless::enabled() {
        crate::headless::platform(platform)
    } else {
        platform
    };
    let application =
        gpui::Application::with_platform(platform).with_quit_mode(gpui::QuitMode::Explicit);

    #[cfg(feature = "components")]
    let application = application.with_assets(gpui_component_assets::Assets);

    application.run(move |cx: &mut App| {
        #[cfg(feature = "components")]
        gpui_component::init(cx);
        // The inspector sees drawn context menus; headless windows only ever get those
        // (no person can dismiss an OS menu there; GPUI_INSPECT turns them on too).
        #[cfg(feature = "components")]
        gpui_component::menu::observe_menus(crate::inspect::menu_observer);
        if crate::headless::enabled() {
            crate::inspect::draw_menus();
        }

        bind_input_keys(cx);
        crate::record::install();

        let menu_tx = command_tx.clone();
        cx.on_action(move |action: &MenuCommand, _cx| {
            let _ = menu_tx.unbounded_send(WindowCommand::MenuAction {
                id: action.id.clone(),
            });
        });

        let window_closed_subscription = cx.on_window_closed(move |_cx, platform_id| {
            let _ = command_tx.unbounded_send(WindowCommand::PlatformClosed { platform_id });
        });

        cx.spawn(async move |cx| {
            let _window_closed_subscription = window_closed_subscription;
            let mut windows = HashMap::<WindowKey, ManagedWindow>::new();
            let mut identity: Option<(String, String)> = None;
            let app_icon = crate::app_icon::SharedIcon::default();

            while let Some(command) = commands.next().await {
                let quit = matches!(command, WindowCommand::Quit);
                cx.update(|cx| {
                    handle_window_command(command, &mut windows, &mut identity, &app_icon, cx)
                });
                if quit {
                    // Dropping the receiver closes the channel: later commands are refused.
                    break;
                }
            }
        })
        .detach();

        cx.activate(true);
        let _ = ready.send(Ok(()));
    });
}

#[cfg(feature = "real-gpui")]
fn handle_window_command(
    command: WindowCommand,
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    identity: &mut Option<(String, String)>,
    app_icon: &crate::app_icon::SharedIcon,
    cx: &mut gpui::App,
) {
    match command {
        WindowCommand::Open {
            runtime_id,
            title,
            window_id,
            width,
            height,
            min_size,
            resizable,
            content_chrome,
            close_request,
            focus,
            blur,
            appearance,
            state_changes,
            window_state,
            runtime,
            reply,
        } => {
            let key = (runtime_id, window_id);
            if let Some(window) = windows.remove(&key) {
                let _ = close_managed_window(window, cx);
            }

            // The template's sizes are template points, as its lengths are.
            let scale = runtime.ui_scale();
            // Read before the window opens: `attach` below borrows the icon again.
            let icon = app_icon
                .borrow()
                .as_ref()
                .and_then(|icon| icon.window_options_icon());
            let result = open_gpui_window(
                WindowOpenConfig {
                    title: title.clone(),
                    window_id,
                    width: width * scale,
                    height: height * scale,
                    min_size: min_size.map(|(width, height)| (width * scale, height * scale)),
                    resizable,
                    content_chrome,
                    close_request,
                    focus,
                    blur,
                    appearance,
                    state_changes,
                    app_id: identity.as_ref().map(|(id, _name)| id.clone()),
                    icon,
                },
                window_state.clone(),
                runtime.clone(),
                cx,
            )
            .map(|(handle, view)| {
                crate::app_icon::attach(&handle, app_icon, cx);
                windows.insert(
                    key,
                    ManagedWindow {
                        handle,
                        view,
                        state: window_state,
                        runtime,
                        min_size,
                        allowance: Allowance::new(content_chrome),
                        scaling: Default::default(),
                        #[cfg(not(target_os = "macos"))]
                        title,
                    },
                );
            });
            send_reply(reply, result);
        }
        WindowCommand::Update {
            runtime_id,
            window_id,
            tree,
            acknowledged_events,
            reply,
        } => {
            let result = update_gpui_window(
                windows,
                (runtime_id, window_id),
                *tree,
                acknowledged_events,
                cx,
            );
            let _ = reply.send(result);
        }
        WindowCommand::Close {
            runtime_id,
            window_id,
            reply,
        } => {
            let result = close_gpui_window(windows, (runtime_id, window_id), cx);
            send_reply(reply, result);
        }
        WindowCommand::AwaitFrame {
            runtime_id,
            window_id,
            timeout,
            reply,
        } => await_gpui_frame(windows, (runtime_id, window_id), timeout, reply, cx),
        WindowCommand::FrameToken {
            runtime_id,
            window_id,
            reply,
        } => gpui_frame_token(windows, (runtime_id, window_id), reply),
        WindowCommand::AwaitFrameAfter {
            runtime_id,
            window_id,
            generation,
            timeout,
            reply,
        } => await_gpui_frame_after(
            windows,
            (runtime_id, window_id),
            generation,
            timeout,
            reply,
            cx,
        ),
        WindowCommand::ShutdownRuntime { runtime_id, reply } => {
            let keys = windows
                .keys()
                .filter(|(owner_id, _window_id)| *owner_id == runtime_id)
                .copied()
                .collect::<Vec<_>>();

            let result = keys
                .into_iter()
                .try_for_each(|key| close_gpui_window(windows, key, cx));
            uninstall_menus_of(runtime_id, windows, cx);

            if let Some(reply) = reply {
                send_reply(reply, result);
            }
        }
        WindowCommand::Quit => {
            for (_key, window) in windows.drain() {
                let _ = close_managed_window(window, cx);
            }
            crate::host::quit(cx);
        }
        WindowCommand::SetAppIdentity {
            identifier,
            name,
            reply,
        } => {
            let requested = (identifier, name);
            let result = match identity {
                Some(existing) if existing != &requested => {
                    Err("application_identity_conflict".to_string())
                }
                Some(_existing) => Ok(()),
                None => {
                    cx.set_app_identity(&requested.0, &requested.1);
                    *identity = Some(requested);
                    Ok(())
                }
            };
            send_reply(reply, result);
        }
        WindowCommand::SetAppIcon { icon, reply } => {
            // Headless windows are never seen: they keep the platform's icon, and a
            // headless app stays out of the Dock.
            let result = if crate::headless::enabled() {
                Ok(())
            } else {
                replace_app_icon(*icon, windows, app_icon, cx)
            };
            send_reply(reply, result);
        }
        WindowCommand::SetTheme {
            mode,
            colors,
            overlay_opacity,
            reply,
        } => {
            let result = set_component_theme(mode, &colors, overlay_opacity, windows, cx);
            send_reply(reply, result);
        }
        WindowCommand::SetFonts {
            fonts,
            family,
            reply,
        } => {
            let result = set_application_fonts(fonts, family, windows, cx);
            send_reply(reply, result);
        }
        WindowCommand::PlatformClosed { platform_id } => {
            handle_platform_window_closed(windows, platform_id);
        }
        WindowCommand::Activate {
            runtime_id,
            window_id,
            focus,
            reply,
        } => {
            let result = activate_gpui_window(windows, (runtime_id, window_id), focus, cx);
            send_reply(reply, result);
        }
        WindowCommand::Announce {
            runtime_id,
            window_id,
            text,
            assertive,
            reply,
        } => {
            let result = match windows.get(&(runtime_id, window_id)) {
                Some(window) => {
                    window
                        .runtime
                        .announcements
                        .announce(window_id, text, assertive);
                    window
                        .handle
                        .update(cx, |_root, native_window, _cx| native_window.refresh())
                        .map_err(|error| error.to_string())
                }
                None => Err("unknown_window".to_string()),
            };
            send_reply(reply, result);
        }
        WindowCommand::PromptPath {
            runtime_id,
            window_id,
            request,
            reply,
        } => {
            let result = prompt_path(windows, (runtime_id, window_id), request, cx);
            send_reply(reply, result);
        }
        WindowCommand::SetMenus {
            runtime_id,
            lines,
            reply,
        } => {
            let result = set_application_menus(runtime_id, &lines, windows, cx);
            send_reply(reply, result);
        }
        WindowCommand::SystemOpen {
            kind,
            target,
            reply,
        } => {
            let path = std::path::Path::new(&target);
            let result = match kind.as_str() {
                "url" => {
                    cx.open_url(&target);
                    Ok(())
                }
                "path" => {
                    cx.open_with_system(path);
                    Ok(())
                }
                "reveal" => {
                    cx.reveal_path(path);
                    Ok(())
                }
                _ => Err(format!("unknown system_open kind: {kind}")),
            };
            send_reply(reply, result);
        }
        // A shortcut left bound by menus since replaced or removed reports nothing.
        WindowCommand::MenuAction { id } if menu_command_installed(cx, &id) => {
            let active = cx.active_window();
            let target = windows
                .values()
                .find(|window| Some(window.handle.window_id()) == active.map(|w| w.window_id()))
                .or_else(|| windows.values().next());
            if let Some(window) = target {
                let window_id = window.view.read(cx).window_id;
                let _ = push_event(
                    &window.runtime,
                    NativeEvent::Command {
                        window_id,
                        event: id,
                        repeat: false,
                    },
                );
            }
        }
        WindowCommand::MenuAction { .. } => {}
        WindowCommand::DropImage { image } => {
            cx.drop_image(image, None);
            // GPUI can present the last scene again without drawing, and that scene may
            // still use the freed texture.
            cx.refresh_windows();
        }
        WindowCommand::Inject {
            runtime_id,
            window_id,
            inputs,
            reply,
        } => {
            let result = inject_gpui_input(windows, (runtime_id, window_id), inputs, cx);
            send_reply(reply, result);
        }
        WindowCommand::Describe {
            runtime_id,
            window_id,
            reply,
        } => {
            let result = windows
                .get(&(runtime_id, window_id))
                .ok_or_else(|| "unknown_window".to_string())
                .and_then(|window| {
                    let handle: gpui::AnyWindowHandle = window.handle.into();
                    let view = window.view.clone();
                    handle
                        .update(cx, |_root, native_window, cx| {
                            // A minimize the window system reported to no GPUI callback
                            // shows here first.
                            view.update(cx, |root, cx| root.report_window_state(native_window, cx));
                            crate::inspect::window_info(
                                native_window,
                                cx,
                                identity.as_ref().map(|(id, _name)| id.as_str()),
                                app_icon,
                            )
                        })
                        .map_err(|error| error.to_string())
                });
            let _ = reply.send(result);
        }
        #[cfg(not(target_os = "macos"))]
        WindowCommand::OsAccessibilityTarget {
            runtime_id,
            window_id,
            redraw,
            reply,
        } => {
            let result = windows
                .get(&(runtime_id, window_id))
                .ok_or_else(|| "unknown_window".to_string())
                .and_then(|window| {
                    let generation = window
                        .state
                        .completed_frame_generation
                        .load(std::sync::atomic::Ordering::Acquire);
                    let handle: gpui::AnyWindowHandle = window.handle.into();
                    let target = handle
                        .update(cx, |_root, native_window, _cx| {
                            if redraw {
                                native_window.refresh();
                            }
                            crate::os_accessibility::target(
                                native_window,
                                &window.title,
                                generation,
                            )
                        })
                        .map_err(|error| error.to_string());
                    if redraw {
                        let until = std::time::Instant::now() + std::time::Duration::from_secs(1);
                        crate::covered::drive(handle, &window.state, until, cx);
                    }
                    target
                });
            let _ = reply.send(result);
        }
        #[cfg(target_os = "macos")]
        WindowCommand::OsAccessibilityStep {
            runtime_id,
            window_id,
            ready_after,
            reply,
        } => {
            let result = windows
                .get(&(runtime_id, window_id))
                .ok_or_else(|| "unknown_window".to_string())
                .and_then(|window| {
                    let generation = window
                        .state
                        .completed_frame_generation
                        .load(std::sync::atomic::Ordering::Acquire);
                    let handle: gpui::AnyWindowHandle = window.handle.into();
                    handle
                        .update(cx, |_root, native_window, _cx| {
                            crate::os_accessibility::step(native_window, generation, ready_after)
                        })
                        .map_err(|error| error.to_string())?
                });
            let _ = reply.send(result);
        }
        WindowCommand::Capture {
            runtime_id,
            window_id,
            reply,
        } => {
            let result = windows
                .get(&(runtime_id, window_id))
                .ok_or_else(|| "unknown_window".to_string())
                .and_then(|window| {
                    let handle: gpui::AnyWindowHandle = window.handle.into();
                    handle
                        .update(cx, |_root, native_window, _cx| {
                            crate::inspect::capture_frame(native_window)
                        })
                        .map_err(|error| error.to_string())?
                });
            let _ = reply.send(result);
        }
        WindowCommand::Clock {
            runtime_id,
            request,
            reply,
        } => {
            let status = crate::clock::apply(request, cx);
            let frames = if request == crate::clock::ClockRequest::Status {
                Vec::new()
            } else {
                let until = std::time::Instant::now() + crate::clock::FRAME_TIMEOUT;
                windows
                    .iter()
                    .filter(|((owner_id, _window_id), _window)| *owner_id == runtime_id)
                    .map(|(_key, window)| {
                        let frame = next_frame(&window.state);
                        crate::covered::drive(window.handle.into(), &window.state, until, cx);
                        frame
                    })
                    .collect()
            };
            let _ = reply.send(Ok(crate::clock::ClockChange { status, frames }));
        }
        WindowCommand::UiScale { runtime_id, reply } => {
            let result = windows
                .iter_mut()
                .filter(|((owner_id, _window_id), _window)| *owner_id == runtime_id)
                .try_for_each(|(_key, window)| {
                    let ManagedWindow {
                        handle,
                        runtime,
                        min_size,
                        allowance,
                        scaling,
                        ..
                    } = window;
                    let Some((width, height)) = *min_size else {
                        return Ok(());
                    };
                    let scale = runtime.ui_scale();
                    handle
                        .update(cx, |_root, native_window, cx| {
                            crate::ui_scale::fit_minimum_size(
                                native_window,
                                cx,
                                width * scale,
                                height * scale,
                                *allowance,
                                scaling,
                            )
                        })
                        .map_err(|error| error.to_string())
                });
            send_reply(reply, result);
        }
        WindowCommand::Environment(work) => work(cx),
        WindowCommand::StreamRedraw(redraw) => redraw_stream(windows, redraw, cx),
    }
}

/// Draws a streamed image's windows again for its new frame and, after a window's next
/// frame, frees the images it no longer shows.
#[cfg(feature = "real-gpui")]
fn redraw_stream(
    windows: &HashMap<WindowKey, ManagedWindow>,
    redraw: crate::stream::Redraw,
    cx: &mut gpui::App,
) {
    for (&(runtime_id, window_id), window) in windows {
        if runtime_id != redraw.runtime_id
            || redraw
                .windows
                .as_ref()
                .is_some_and(|ids| !ids.contains(&window_id))
        {
            continue;
        }
        let released: Vec<_> = redraw
            .release
            .iter()
            .filter(|(id, _image)| *id == window_id)
            .map(|(_id, image)| image.clone())
            .collect();
        let view = window.view.clone();
        let _ = window.handle.update(cx, |_root, native_window, cx| {
            view.update(cx, |_view, cx| cx.notify());
            native_window.refresh();
            if !released.is_empty() {
                native_window.on_next_frame(move |native_window, _cx| {
                    for image in released {
                        let _ = native_window.drop_image(image);
                    }
                });
            }
        });
    }
}

#[cfg(feature = "real-gpui")]
fn set_application_menus(
    runtime_id: u64,
    lines: &[String],
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let specs = parse_menu_lines(lines)?;
    if specs.is_empty() {
        uninstall_menus(windows, cx);
        return Ok(());
    }
    let build = |specs: &[MenuSpec]| -> Vec<gpui::Menu> {
        specs
            .iter()
            .map(|spec| gpui::Menu {
                name: spec.name.clone().into(),
                items: spec
                    .items
                    .iter()
                    .map(|item| match item {
                        MenuItemSpec::Separator => gpui::MenuItem::separator(),
                        MenuItemSpec::Command { label, id, .. } => {
                            gpui::MenuItem::action(label.clone(), MenuCommand { id: id.clone() })
                        }
                    })
                    .collect(),
                disabled: false,
            })
            .collect()
    };
    // Plain keys stay with focused text fields; only chords are bound. A repeated
    // `set_menus` binds only shortcuts it hasn't bound already. Bound at the window's
    // root context, so a focused text field's own binding for the same chord (select
    // all, undo) wins inside it; unscoped bindings would tie with it and, bound later, win.
    #[cfg(feature = "components")]
    let menu_context = Some("Root");
    #[cfg(not(feature = "components"))]
    let menu_context = None;
    let installed = cx.default_global::<InstalledMenus>();
    installed.owner = Some(runtime_id);
    installed.commands = specs
        .iter()
        .flat_map(|spec| spec.items.iter())
        .filter_map(|item| match item {
            MenuItemSpec::Command { id, .. } => Some(id.clone()),
            MenuItemSpec::Separator => None,
        })
        .collect();
    let mut bindings = Vec::new();
    for item in specs.iter().flat_map(|spec| spec.items.iter()) {
        if let MenuItemSpec::Command {
            id,
            shortcut: Some(shortcut),
            ..
        } = item
        {
            if !gpui_core::window_codec::plain_key_shortcut(shortcut)
                && installed.bound.insert((id.clone(), shortcut.clone()))
            {
                bindings.push(gpui::KeyBinding::new(
                    &gpui_keystrokes(shortcut),
                    MenuCommand { id: id.clone() },
                    menu_context,
                ));
            }
        }
    }
    let menus = build(&specs);

    cx.bind_keys(bindings);

    #[cfg(feature = "components")]
    {
        let owned = build(&specs).into_iter().map(|menu| menu.owned()).collect();
        gpui_component::GlobalState::global_mut(cx).set_app_menus(owned);
    }

    cx.set_menus(menus);

    // Windows and Linux have no system menu bar: draw gpui-component's inside each window.
    #[cfg(all(feature = "components", not(target_os = "macos")))]
    for window in windows.values() {
        window.view.update(cx, |root, cx| {
            match &root.menu_bar {
                Some(menu_bar) => menu_bar.update(cx, |bar, cx| bar.reload(cx)),
                None => root.menu_bar = Some(gpui_component::menu::AppMenuBar::new(cx)),
            }
            cx.notify();
        });
    }
    #[cfg(not(all(feature = "components", not(target_os = "macos"))))]
    let _ = windows;

    Ok(())
}

/// What `set_menus` installed: the runtime they belong to (windows opened afterwards get
/// the in-window menu bar too), their command ids, and the shortcuts already bound (menu
/// command id and shortcut; the keymap keeps them after the menus change).
#[cfg(feature = "real-gpui")]
#[derive(Default)]
struct InstalledMenus {
    owner: Option<u64>,
    commands: std::collections::HashSet<String>,
    bound: std::collections::HashSet<(String, String)>,
}

#[cfg(feature = "real-gpui")]
impl gpui::Global for InstalledMenus {}

/// Whether the installed menus have an item for command `id`.
#[cfg(feature = "real-gpui")]
fn menu_command_installed(cx: &gpui::App, id: &str) -> bool {
    cx.try_global::<InstalledMenus>()
        .is_some_and(|menus| menus.commands.contains(id))
}

/// Removes the menus runtime `runtime_id` installed, which describe its commands: the app
/// outlives a runtime, and the next one's windows must not show them.
#[cfg(feature = "real-gpui")]
fn uninstall_menus_of(
    runtime_id: u64,
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    cx: &mut gpui::App,
) {
    if cx
        .try_global::<InstalledMenus>()
        .is_some_and(|menus| menus.owner == Some(runtime_id))
    {
        uninstall_menus(windows, cx);
    }
}

/// No application menus: none in the system menu bar, no in-window menu bar, and their
/// shortcuts report nothing.
#[cfg(feature = "real-gpui")]
fn uninstall_menus(windows: &mut HashMap<WindowKey, ManagedWindow>, cx: &mut gpui::App) {
    let installed = cx.default_global::<InstalledMenus>();
    installed.owner = None;
    installed.commands.clear();

    #[cfg(feature = "components")]
    gpui_component::GlobalState::global_mut(cx).set_app_menus(Vec::new());

    cx.set_menus(Vec::new());

    #[cfg(all(feature = "components", not(target_os = "macos")))]
    for window in windows.values() {
        window.view.update(cx, |root, cx| {
            if root.menu_bar.take().is_some() {
                cx.notify();
            }
        });
    }
    #[cfg(not(all(feature = "components", not(target_os = "macos"))))]
    let _ = windows;
}

/// Gives a newly opened window the in-window menu bar when menus were already set
/// (Windows and Linux; macOS uses the system menu bar).
#[cfg(feature = "real-gpui")]
fn attach_menu_bar(view: &gpui::Entity<ElixirRoot>, cx: &mut gpui::App) {
    #[cfg(all(feature = "components", not(target_os = "macos")))]
    if cx
        .try_global::<InstalledMenus>()
        .is_some_and(|menus| menus.owner.is_some())
    {
        view.update(cx, |root, cx| {
            root.menu_bar = Some(gpui_component::menu::AppMenuBar::new(cx));
            cx.notify();
        });
    }
    #[cfg(not(all(feature = "components", not(target_os = "macos"))))]
    let _ = (view, cx);
}

#[cfg(feature = "components")]
fn set_component_theme(
    mode: NativeThemeMode,
    colors: &[(String, u32)],
    overlay_opacity: Option<f64>,
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let mode = match mode {
        NativeThemeMode::Light => gpui_component::ThemeMode::Light,
        NativeThemeMode::Dark => gpui_component::ThemeMode::Dark,
    };
    crate::theme_colors::apply(mode, colors, overlay_opacity, cx)?;

    windows.values().try_for_each(|window| {
        window
            .handle
            .update(cx, |_root, native_window, _cx| native_window.refresh())
            .map_err(|error| error.to_string())
    })
}

#[cfg(all(feature = "real-gpui", not(feature = "components")))]
fn set_component_theme(
    _mode: NativeThemeMode,
    _colors: &[(String, u32)],
    _overlay_opacity: Option<f64>,
    _windows: &mut HashMap<WindowKey, ManagedWindow>,
    _cx: &mut gpui::App,
) -> Result<(), String> {
    Err("components_disabled".to_string())
}

/// Makes `icon` the application's and every open window's. When that fails nothing has
/// changed: the windows keep the icon they had, and so do windows opened later.
#[cfg(feature = "real-gpui")]
fn replace_app_icon(
    icon: crate::app_icon::AppIcon,
    windows: &HashMap<WindowKey, ManagedWindow>,
    app_icon: &crate::app_icon::SharedIcon,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let open = windows
        .values()
        .filter_map(|window| {
            window
                .handle
                .update(cx, |_root, native_window, _cx| {
                    crate::app_icon::NativeWindow::of(native_window)
                })
                .ok()
                .flatten()
        })
        .collect::<Vec<_>>();
    let mut installed = crate::app_icon::InstalledIcon::new(icon);
    installed.replace_on(&open)?;
    // The previous icon's native icons go only now, when no window shows them.
    *app_icon.borrow_mut() = Some(installed);
    Ok(())
}

/// Releases per-window runtime maps when a window closes (either programmatically or via
/// platform close) so stale input values, focus handles and inspector layers do not leak.
#[cfg(feature = "real-gpui")]
fn forget_window_state(runtime: &SharedRuntime, window_id: u64) {
    runtime.inspector.forget(window_id);
    runtime.tooltips.forget(window_id);
    runtime.announcements.forget(window_id);
    if let Ok(mut bounds) = runtime.element_bounds.lock() {
        bounds.forget_window(window_id);
    }
    let window_input_prefix = format!("gpui-elixir-input-{window_id}-");
    if let Ok(mut input_values) = runtime.input_values.lock() {
        input_values.retain(|key, _value| !key.starts_with(&window_input_prefix));
    }
    if let Ok(mut text_fields) = runtime.text_fields.lock() {
        text_fields.retain(|(owner, _id), _field| *owner != window_id);
    }
    if let Ok(mut handles) = runtime.focus_handles.lock() {
        handles.retain(|(owner, _id), _handle| *owner != window_id);
    }
    if let Ok(mut bindings) = runtime.focus_bindings.lock() {
        bindings.retain(|(owner, _id), _binding| *owner != window_id);
    }
    if let Ok(mut observers) = runtime.focus_observers.lock() {
        observers.retain(|(owner, _id)| *owner != window_id);
    }
    if let Ok(mut requests) = runtime.focus_requests.lock() {
        requests.retain(|(owner, _id), _req| *owner != window_id);
    }
    if let Ok(mut refocusing) = runtime.refocusing.lock() {
        refocusing.retain(|(owner, _id)| *owner != window_id);
    }
    if let Ok(mut hover) = runtime.item_drag_hover.lock() {
        hover.remove(&window_id);
    }
    if let Ok(mut pending) = runtime.item_drag_pending.lock() {
        pending.remove(&window_id);
    }
    if let Ok(mut held) = runtime.pointer_held.lock() {
        held.retain(|(owner, _id), _instant| *owner != window_id);
    }
}

#[cfg(feature = "real-gpui")]
fn handle_platform_window_closed(
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    platform_id: gpui::WindowId,
) {
    let key = windows
        .iter()
        .find_map(|(key, window)| (window.handle.window_id() == platform_id).then_some(*key));

    if let Some(key) = key {
        if let Some(window) = windows.remove(&key) {
            forget_window_state(&window.runtime, key.1);
            let _ = push_event(
                &window.runtime,
                NativeEvent::WindowClosed { window_id: key.1 },
            );
        }
    }
    crate::record::forget(platform_id);
}

#[cfg(feature = "real-gpui")]
fn send_reply(reply: WindowCommandReply, result: Result<(), String>) {
    let _ = reply.send(result);
}

#[cfg(feature = "real-gpui")]
/// Gives the window its new tree; returns the tree's generation.
fn update_gpui_window(
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    tree: ElementNode,
    acknowledged_events: u64,
    cx: &mut gpui::App,
) -> Result<u64, String> {
    let window = windows
        .get(&key)
        .ok_or_else(|| "unknown_window".to_string())?;
    let generation = window
        .state
        .replace_tree(tree, acknowledged_events)
        .ok_or_else(|| "runtime_lock_failed".to_string())?;

    let view = window.view.clone();

    let result = window.handle.update(cx, |_root, native_window, cx| {
        native_window.defer(cx, move |native_window, cx| {
            view.update(cx, |_view, cx| cx.notify());
            native_window.refresh();
            cx.refresh_windows();
        });
    });
    result
        .map(|()| generation)
        .map_err(|error| error.to_string())
}

#[cfg(feature = "real-gpui")]
fn await_gpui_frame(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    timeout: std::time::Duration,
    reply: WindowCommandReply,
    cx: &mut gpui::App,
) {
    use std::sync::atomic::Ordering;

    let Some(window) = windows.get(&key) else {
        send_reply(reply, Err("unknown_window".to_string()));
        return;
    };

    let target = window.state.requested_generation.load(Ordering::Acquire);
    await_generation(
        &window.state.rendered_generation,
        &window.state.frame_waiters,
        target,
        reply,
    );
    let until = std::time::Instant::now() + timeout;
    crate::covered::drive(window.handle.into(), &window.state, until, cx);
}

/// Completes with the first frame of `state`'s window prepared after now: the frame
/// that draws what changed since.
#[cfg(feature = "real-gpui")]
fn next_frame(state: &WindowState) -> std::sync::mpsc::Receiver<Result<(), String>> {
    use std::sync::atomic::Ordering;

    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let target = state.scheduled_frame_generation.load(Ordering::Acquire) + 1;
    await_generation(
        &state.completed_frame_generation,
        &state.next_frame_waiters,
        target,
        reply,
    );
    receiver
}

#[cfg(feature = "real-gpui")]
fn gpui_frame_token(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    reply: WindowGenerationReply,
) {
    use std::sync::atomic::Ordering;

    let result = windows
        .get(&key)
        .map(|window| {
            window
                .state
                .completed_frame_generation
                .load(Ordering::Acquire)
        })
        .ok_or_else(|| "unknown_window".to_string());
    let _ = reply.send(result);
}

#[cfg(all(feature = "real-gpui", any(target_os = "macos", target_os = "linux")))]
pub(crate) fn await_frame_after(
    runtime: &ResourceArc<RuntimeResource>,
    window_id: u64,
    generation: u64,
    timeout: std::time::Duration,
) -> Result<(), String> {
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let command = WindowCommand::AwaitFrameAfter {
        runtime_id: runtime.id,
        window_id,
        generation,
        timeout,
        reply,
    };
    crate::nif::execute_window_command_with_timeout(runtime, command, receiver, timeout)
}

#[cfg(feature = "real-gpui")]
fn await_gpui_frame_after(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    generation: u64,
    timeout: std::time::Duration,
    reply: WindowCommandReply,
    cx: &mut gpui::App,
) {
    let Some(window) = windows.get(&key) else {
        send_reply(reply, Err("unknown_window".to_string()));
        return;
    };

    await_generation(
        &window.state.completed_frame_generation,
        &window.state.next_frame_waiters,
        generation.saturating_add(1),
        reply,
    );
    let until = std::time::Instant::now() + timeout;
    crate::covered::drive(window.handle.into(), &window.state, until, cx);
}

#[cfg(feature = "real-gpui")]
fn close_gpui_window(
    windows: &mut HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let window = windows
        .remove(&key)
        .ok_or_else(|| "unknown_window".to_string())?;
    let runtime = window.runtime.clone();
    forget_window_state(&runtime, key.1);
    close_managed_window(window, cx)?;
    push_event(&runtime, NativeEvent::WindowClosed { window_id: key.1 })
        .map_err(|_error| "runtime_lock_failed".to_string())
}

#[cfg(feature = "real-gpui")]
fn activate_gpui_window(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    focus: bool,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let window = windows
        .get(&key)
        .ok_or_else(|| "unknown_window".to_string())?;
    if focus {
        // Takes focus. On Windows gpui's activate presses a synthetic Alt (SendInput) so
        // SetForegroundWindow is allowed from the background.
        cx.activate(true);
    }
    window
        .handle
        .update(cx, |_root, native_window, _cx| {
            if focus {
                native_window.activate_window()
            } else if !native_window.is_window_active() {
                // Taskbar flash (Windows), Dock bounce (macOS), urgency hint (Linux).
                native_window.request_attention()
            }
        })
        .map_err(|error| error.to_string())
}

/// Dispatches `inputs` into a window in order, as its platform window would deliver them:
/// through the window, not the root view (listeners update the root view themselves).
/// A keystroke goes to key bindings first and then, as typing does, the focused input.
/// A file drag leaving a window that has closed meanwhile (an app's drag-enter handler
/// may close it) ends the app's drag of those files, which nothing else would end.
#[cfg(feature = "real-gpui")]
fn inject_gpui_input(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    inputs: Vec<crate::inspect::InjectedAction>,
    cx: &mut gpui::App,
) -> Result<(), String> {
    use crate::inspect::InjectedAction;

    let leaving = matches!(
        inputs[..],
        [InjectedAction::Platform(gpui::PlatformInput::FileDrop(
            gpui::FileDropEvent::Exited
        ))]
    );
    let Some(window) = windows.get(&key) else {
        if leaving {
            cx.end_external_paths_drag();
            return Ok(());
        }
        return Err("unknown_window".to_string());
    };
    let runtime = window.runtime.clone();
    let view = window.view.clone();
    let handle: gpui::AnyWindowHandle = window.handle.into();
    let window_id = handle.window_id();
    let result = handle
        .update(cx, |_root, native_window, cx| {
            for input in inputs {
                match input {
                    InjectedAction::Platform(input) => {
                        let input = crate::inspect::to_window_position(
                            input,
                            content_bounds(native_window).origin,
                        );
                        crate::headless::note_input(window_id, &input);
                        native_window.dispatch_event(input, cx);
                    }
                    // Pressed and released, as a keyboard does: a focused button
                    // activates on the release of Enter or Space. The release comes on a
                    // later turn of the main loop, as the platform's does, once what the
                    // press started (a text field's edit) has run.
                    InjectedAction::Keystroke(keystroke) => {
                        native_window.dispatch_keystroke(keystroke.clone(), cx);
                        native_window
                            .spawn(cx, async move |cx| {
                                let _ = cx.update(|window, cx| {
                                    window.dispatch_event(
                                        gpui::PlatformInput::KeyUp(gpui::KeyUpEvent { keystroke }),
                                        cx,
                                    )
                                });
                            })
                            .detach();
                    }
                    // A key down without its release, a first press or an auto-repeat of
                    // the key held down; `key_up` releases it.
                    InjectedAction::KeyDown { keystroke, is_held } => {
                        native_window.dispatch_key_down(keystroke, is_held, cx);
                    }
                    InjectedAction::Resize(size) => {
                        let size = window_size_for_content(native_window, size);
                        native_window.resize(size)
                    }
                    InjectedAction::Activate => {
                        cx.activate(true);
                        native_window.activate_window();
                    }
                    InjectedAction::Focus(id) => {
                        let focus = runtime
                            .focus_handles
                            .lock()
                            .ok()
                            .and_then(|handles| handles.get(&(key.1, id.clone())).cloned())
                            .ok_or_else(|| format!("not_focusable: {id}"))?;
                        focus.focus(native_window, cx);
                    }
                    InjectedAction::Blur => native_window.blur(cx),
                    InjectedAction::Window(op) => {
                        crate::window_state::apply(native_window, cx, op)?;
                        view.update(cx, |root, cx| root.report_window_state(native_window, cx));
                    }
                    // The collection scrolls when it next renders.
                    InjectedAction::Reveal {
                        collection,
                        position,
                    } => {
                        runtime
                            .inspector
                            .request_reveal(key.1, collection, position);
                        view.update(cx, |_root, cx| cx.notify());
                    }
                    // Through the input handler of the focused element, as the platform's
                    // input method edits it.
                    InjectedAction::Compose(composition) => native_window
                        .with_input_handler(cx, |handler, window, cx| {
                            composition.apply(handler, window, cx)
                        })
                        .ok_or_else(|| {
                            "no_text_input: nothing focused in the window takes text input"
                                .to_string()
                        })??,
                }
            }
            Ok(())
        })
        .map_err(|error| error.to_string());
    if result.is_err() && leaving {
        cx.end_external_paths_drag();
        return Ok(());
    }
    result?
}

/// What `prompt_path` asks for: `mode` is `open` (one file), `open_many`, `folder` or `save`
/// (a new file's path, starting in `directory` with `name` filled in).
#[derive(Debug)]
pub(crate) struct PathRequest {
    pub(crate) event: String,
    pub(crate) mode: String,
    pub(crate) directory: String,
    pub(crate) name: String,
}

#[cfg(feature = "real-gpui")]
fn prompt_path(
    windows: &HashMap<WindowKey, ManagedWindow>,
    key: WindowKey,
    request: PathRequest,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let runtime = windows
        .get(&key)
        .ok_or_else(|| "unknown_window".to_string())?
        .runtime
        .clone();
    let PathRequest {
        event,
        mode,
        directory,
        name,
    } = request;
    let some = |text: String| (!text.is_empty()).then_some(text);

    let chosen: futures::future::BoxFuture<
        'static,
        Result<Option<Vec<std::path::PathBuf>>, String>,
    > = match mode.as_str() {
        "save" => {
            let receiver =
                cx.prompt_for_new_path(std::path::Path::new(&directory), some(name).as_deref());
            Box::pin(async move {
                match receiver.await {
                    Ok(Ok(path)) => Ok(path.map(|path| vec![path])),
                    Ok(Err(error)) => Err(error.to_string()),
                    Err(error) => Err(error.to_string()),
                }
            })
        }
        "open" | "open_many" | "folder" => {
            let receiver = cx.prompt_for_paths(gpui::PathPromptOptions {
                files: mode != "folder",
                directories: mode == "folder",
                multiple: mode == "open_many",
                prompt: None,
            });
            Box::pin(async move {
                match receiver.await {
                    Ok(Ok(paths)) => Ok(paths),
                    Ok(Err(error)) => Err(error.to_string()),
                    Err(error) => Err(error.to_string()),
                }
            })
        }
        other => return Err(format!("unknown_path_mode: {other}")),
    };

    let window_id = key.1;
    cx.foreground_executor()
        .spawn(async move {
            // A dialog the system couldn't show reads as cancelled; the reason goes to stderr.
            let value = match chosen.await {
                // A name that isn't valid Unicode can't travel as text without becoming a
                // different name, so it reads as cancelled rather than naming another file.
                Ok(Some(paths)) => match paths
                    .into_iter()
                    .map(|path| path.into_os_string().into_string())
                    .collect::<Result<Vec<_>, _>>()
                {
                    Ok(paths) => EventValue::Strings(paths),
                    Err(path) => {
                        eprintln!("gpui: chosen path isn't valid Unicode: {path:?}");
                        EventValue::Nil
                    }
                },
                Ok(None) => EventValue::Nil,
                Err(error) => {
                    eprintln!("gpui: path dialog failed: {error}");
                    EventValue::Nil
                }
            };
            let _ = push_event(
                &runtime,
                NativeEvent::Input {
                    kind: InputKind::Change,
                    window_id,
                    event,
                    value: Some(value),
                    masked: false,
                },
            );
        })
        .detach();
    Ok(())
}

#[cfg(feature = "real-gpui")]
fn close_managed_window(window: ManagedWindow, cx: &mut gpui::App) -> Result<(), String> {
    window
        .handle
        .update(cx, |_root, native_window, _cx| {
            native_window.remove_window()
        })
        .map_err(|error| error.to_string())
}

#[cfg(feature = "real-gpui")]
struct WindowOpenConfig {
    title: String,
    window_id: u64,
    width: f32,
    height: f32,
    min_size: Option<(f32, f32)>,
    resizable: bool,
    content_chrome: bool,
    close_request: bool,
    focus: bool,
    blur: bool,
    appearance: bool,
    /// The root view hears the window's state change (`:state`).
    state_changes: bool,
    /// The application identity's id: the X11 WM_CLASS / Wayland app_id a Linux desktop
    /// entry's StartupWMClass matches.
    app_id: Option<String>,
    /// The application icon for X11's `_NET_WM_ICON` (`crate::app_icon`).
    icon: Option<Arc<image::RgbaImage>>,
}

#[cfg(feature = "real-gpui")]
fn open_gpui_window(
    config: WindowOpenConfig,
    window_state: SharedWindow,
    runtime: SharedRuntime,
    cx: &mut gpui::App,
) -> Result<
    (
        gpui::WindowHandle<NativeWindowRoot>,
        gpui::Entity<ElixirRoot>,
    ),
    String,
> {
    use gpui::{
        px, size, AppContext, Bounds, TitlebarOptions, WindowBounds, WindowDecorations,
        WindowOptions,
    };

    let WindowOpenConfig {
        title,
        window_id,
        width,
        height,
        min_size,
        resizable,
        content_chrome,
        close_request,
        focus,
        blur,
        appearance,
        state_changes,
        app_id,
        icon,
    } = config;
    // Fit the requested size into the primary display's work area (minus the taskbar,
    // dock or panels, a margin, and room for a title bar the system draws) and center its
    // frame there, so all of a 1440x900 window, or a 1280x800 one at a UI scale of 1.5,
    // can be reached on a 1280x800 screen.
    let allowance = Allowance::new(content_chrome);
    let opening = crate::ui_scale::opening_area(cx, allowance.title_bar);
    let (width, height, min_size) = fit_to_work_area(
        width,
        height,
        min_size,
        opening.map(|([_x, _y, work_width, work_height], _title_bar)| (work_width, work_height)),
        allowance,
    );
    let bounds = match opening {
        Some((work, title_bar)) => {
            let (x, y) = centered_in_work_area(work, (width, height), title_bar);
            Bounds::new(gpui::point(px(x), px(y)), size(px(width), px(height)))
        }
        None => Bounds::centered(None, size(px(width), px(height)), cx),
    };
    let window_min_size = min_size.map(|(width, height)| size(px(width), px(height)));
    let titlebar = content_chrome.then(|| TitlebarOptions {
        title: Some(title.clone().into()),
        appears_transparent: true,
        traffic_light_position: Some(gpui::point(px(9.0), px(9.0))),
    });
    let titlebar = if content_chrome {
        titlebar
    } else {
        Some(TitlebarOptions {
            title: Some(title.clone().into()),
            ..Default::default()
        })
    };
    let window_decorations = content_chrome.then_some(WindowDecorations::Client);
    let view = cx.new(|_cx| {
        ElixirRoot::new(
            window_state,
            runtime.clone(),
            window_id,
            focus,
            blur,
            appearance,
        )
        .reporting_state(state_changes)
    });
    let view_for_root = view.clone();

    let handle = cx
        .open_window(
            WindowOptions {
                window_bounds: Some(WindowBounds::Windowed(bounds)),
                is_resizable: resizable,
                window_min_size,
                titlebar,
                app_owns_titlebar_drag: content_chrome,
                window_decorations,
                app_id,
                icon,
                ..Default::default()
            },
            |native_window, cx| {
                native_window.set_window_title(&title);
                crate::window_state::opened(native_window, cx);
                crate::record::register(
                    native_window.window_handle().window_id(),
                    &runtime,
                    window_id,
                );
                if close_request {
                    let runtime = runtime.clone();
                    native_window.on_window_should_close(cx, move |_window, _cx| {
                        let _ = push_event(&runtime, NativeEvent::WindowCloseRequest { window_id });
                        false
                    });
                }
                native_window_root(view_for_root.clone(), native_window, cx)
            },
        )
        .map_err(|error| error.to_string())?;

    attach_menu_bar(&view, cx);
    Ok((handle, view))
}

#[cfg(feature = "components")]
fn native_window_root(
    view: gpui::Entity<ElixirRoot>,
    native_window: &mut gpui::Window,
    cx: &mut gpui::App,
) -> gpui::Entity<NativeWindowRoot> {
    use gpui::AppContext;

    cx.new(|cx| gpui_component::Root::new(view, native_window, cx))
}

#[cfg(not(feature = "components"))]
fn native_window_root(
    view: gpui::Entity<ElixirRoot>,
    _native_window: &mut gpui::Window,
    _cx: &mut gpui::App,
) -> gpui::Entity<NativeWindowRoot> {
    view
}

/// Room left above a window's content for a title bar the system draws (macOS 28 points,
/// Windows about 31, X11 window managers' frames 30 to 45): its real height is known only
/// once the window is on screen.
const SYSTEM_TITLE_BAR: f32 = 40.0;

/// What a window leaves free of its screen's work area, whether it opens or grows to its
/// minimum at a new UI scale: a `margin` at every edge and room for a `title_bar` the
/// system draws above its content (none when the window draws its own chrome), in window
/// points, so a window never grows larger than it would open.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Allowance {
    pub(crate) margin: f32,
    pub(crate) title_bar: f32,
}

impl Allowance {
    pub(crate) fn new(content_chrome: bool) -> Self {
        Self {
            margin: 8.0,
            title_bar: if content_chrome {
                0.0
            } else {
                SYSTEM_TITLE_BAR
            },
        }
    }

    /// The allowance in units `scale` of which make a window point.
    pub(crate) fn scaled(self, scale: f32) -> Self {
        Self {
            margin: self.margin * scale,
            title_bar: self.title_bar * scale,
        }
    }
}

/// The title bar a window opens with and where the platform puts it: `height` above the
/// content, of which `above_origin` lies above the origin the window opens at (none where
/// the frame's top-left corner goes to the origin, half on Windows, where GPUI spreads the
/// frame evenly around the bounds it opens with).
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct TitleBarPlacement {
    pub(crate) height: f32,
    pub(crate) above_origin: f32,
}

/// Where a window of `size` (its content, with `title_bar` above it) opens: the origin
/// that centers its frame in `work` (`[x, y, width, height]`), the frame's top-left
/// corner inside it.
pub(crate) fn centered_in_work_area(
    work: [f32; 4],
    size: (f32, f32),
    title_bar: TitleBarPlacement,
) -> (f32, f32) {
    let [x, y, width, height] = work;
    (
        (x + (width - size.0) / 2.0).max(x),
        (y + (height - size.1 - title_bar.height) / 2.0).max(y) + title_bar.above_origin,
    )
}

/// Shrinks a requested window size (and minimum size) to fit a work area of `work`
/// logical pixels, less `allowance`. Without a known work area the request is kept.
pub(crate) fn fit_to_work_area(
    width: f32,
    height: f32,
    min_size: Option<(f32, f32)>,
    work: Option<(f32, f32)>,
    allowance: Allowance,
) -> (f32, f32, Option<(f32, f32)>) {
    match work {
        Some((work_width, work_height)) if work_width > 0.0 && work_height > 0.0 => {
            let max_width = (work_width - 2.0 * allowance.margin).max(320.0);
            let max_height =
                (work_height - 2.0 * allowance.margin - allowance.title_bar).max(240.0);
            let min_size = min_size.map(|(w, h)| (w.min(max_width), h.min(max_height)));
            (width.min(max_width), height.min(max_height), min_size)
        }
        _ => (width, height, min_size),
    }
}

#[cfg(all(test, feature = "real-gpui"))]
mod decoration_fit_tests {
    use super::{decoration_fit, gpui};
    use gpui::{px, size, Edges, Pixels};

    fn decorated(tiled_left: bool) -> Edges<Pixels> {
        Edges {
            left: if tiled_left { px(0.0) } else { px(13.0) },
            ..Edges::all(px(13.0))
        }
    }

    #[test]
    fn decorations_appearing_or_going_resize_the_window_by_them() {
        let opened = decoration_fit(
            true,
            size(px(301.), px(203.)),
            Edges::default(),
            decorated(false),
        );
        assert_eq!(opened.resize, Some(size(px(327.), px(229.))));
        assert_eq!(opened.sized_for, decorated(false));

        let server = decoration_fit(
            true,
            size(px(327.), px(229.)),
            decorated(false),
            Edges::default(),
        );
        assert_eq!(server.resize, Some(size(px(301.), px(203.))));
    }

    #[test]
    fn tiling_maximizing_and_restoring_never_resize() {
        let mut sized_for = decorated(false);
        for _round in 0..2 {
            // Snapped to the left edge: the window system sizes it, its left has no shadow.
            let snapped =
                decoration_fit(false, size(px(640.), px(1024.)), sized_for, decorated(true));
            assert_eq!(snapped.resize, None);
            // Restored to its floating size, which already has room for the decorations.
            let unsnapped = decoration_fit(
                true,
                size(px(327.), px(229.)),
                snapped.sized_for,
                decorated(false),
            );
            assert_eq!(unsnapped.resize, None);
            // Maximized (no decorations at all) and restored.
            let maximized = decoration_fit(
                false,
                size(px(1280.), px(1024.)),
                unsnapped.sized_for,
                Edges::default(),
            );
            assert_eq!(maximized.resize, None);
            let restored = decoration_fit(
                true,
                size(px(327.), px(229.)),
                maximized.sized_for,
                decorated(false),
            );
            assert_eq!(restored.resize, None);
            sized_for = restored.sized_for;
        }
        assert_eq!(sized_for, decorated(false));
    }
}

#[cfg(test)]
mod fit_tests {
    use super::{centered_in_work_area, fit_to_work_area, Allowance, TitleBarPlacement};

    const TITLE_BAR_AT_ORIGIN: TitleBarPlacement = TitleBarPlacement {
        height: 40.0,
        above_origin: 0.0,
    };

    #[test]
    fn a_window_opens_centered_in_the_work_area_with_its_title_bar() {
        // A 1280x800 screen with a 32-point panel at the top: a 1264x712 window and its
        // 40-point title bar, which goes where the window opens, sit 8 points in from the
        // work area's edges.
        assert_eq!(
            centered_in_work_area(
                [0.0, 32.0, 1280.0, 768.0],
                (1264.0, 712.0),
                TITLE_BAR_AT_ORIGIN
            ),
            (8.0, 40.0)
        );
        // Windows spreads the frame around the bounds: half the title bar goes above the
        // origin, which moves down by it.
        assert_eq!(
            centered_in_work_area(
                [0.0, 32.0, 1280.0, 768.0],
                (1264.0, 712.0),
                TitleBarPlacement {
                    height: 40.0,
                    above_origin: 20.0
                }
            ),
            (8.0, 60.0)
        );
        // No title bar (X11 without a window manager, or the app's own chrome): the
        // content itself is centered, as far from the bottom as from the top.
        let none = TitleBarPlacement {
            height: 0.0,
            above_origin: 0.0,
        };
        assert_eq!(
            centered_in_work_area([0.0, 0.0, 1280.0, 800.0], (1264.0, 744.0), none),
            (8.0, 28.0)
        );
        // Larger than the work area (a minimum it can't shrink below): its top-left
        // corner stays in it.
        assert_eq!(
            centered_in_work_area([0.0, 32.0, 1280.0, 768.0], (1400.0, 900.0), none),
            (0.0, 32.0)
        );
    }

    #[test]
    fn large_windows_shrink_to_the_work_area_less_the_allowance() {
        let allowance = Allowance::new(false);
        let (w, h, min) = fit_to_work_area(
            1440.0,
            900.0,
            Some((900.0, 600.0)),
            Some((1024.0, 768.0)),
            allowance,
        );
        assert_eq!((w, h), (1008.0, 712.0));
        assert_eq!(min, Some((900.0, 600.0)));

        // A window drawing its own title bar needs no room for the system's.
        let (w, h, _min) = fit_to_work_area(
            1440.0,
            900.0,
            None,
            Some((1024.0, 768.0)),
            Allowance::new(true),
        );
        assert_eq!((w, h), (1008.0, 752.0));
    }

    #[test]
    fn minimum_size_never_exceeds_the_work_area() {
        let (_, _, min) = fit_to_work_area(
            800.0,
            600.0,
            Some((900.0, 700.0)),
            Some((800.0, 640.0)),
            Allowance::new(false),
        );
        assert_eq!(min, Some((784.0, 584.0)));
    }

    #[test]
    fn unknown_work_area_keeps_the_request() {
        assert_eq!(
            fit_to_work_area(1440.0, 900.0, None, None, Allowance::new(false)),
            (1440.0, 900.0, None)
        );
    }
}

#[cfg(all(test, feature = "real-gpui"))]
mod file_drag_tests {
    use super::inject_gpui_input;
    use crate::gpui;
    use crate::inspect::InjectedAction;
    use std::collections::HashMap;

    struct Blank;

    impl gpui::Render for Blank {
        fn render(
            &mut self,
            _window: &mut gpui::Window,
            _cx: &mut gpui::Context<Self>,
        ) -> impl gpui::IntoElement {
            use gpui::Styled;
            gpui::div().size_full()
        }
    }

    fn exit() -> Vec<InjectedAction> {
        vec![InjectedAction::Platform(gpui::PlatformInput::FileDrop(
            gpui::FileDropEvent::Exited,
        ))]
    }

    #[gpui::test]
    fn a_drag_whose_window_closed_ends_when_it_leaves(cx: &mut gpui::TestAppContext) {
        use gpui::{point, px, size, IntoElement};

        let (view, cx) = cx.add_window_view(|_window, _cx| Blank);
        cx.draw(
            point(px(0.0), px(0.0)),
            size(px(200.0), px(120.0)),
            |_window, _cx| view.clone().into_any_element(),
        );
        cx.simulate_event(gpui::FileDropEvent::Entered {
            position: point(px(20.0), px(20.0)),
            paths: gpui::ExternalPaths(smallvec::smallvec![std::path::PathBuf::from("/a")]),
        });
        cx.update(|window, _cx| window.remove_window());
        cx.run_until_parked();
        // The window is gone, the drag of its files is not.
        assert!(cx.cx.update(|cx| cx.has_active_drag()));

        // Other input for a window that is gone is refused; leaving ends the drag.
        let no_windows = HashMap::new();
        let blur = vec![InjectedAction::Blur];
        assert_eq!(
            cx.cx
                .update(|cx| inject_gpui_input(&no_windows, (1, 7), blur, cx)),
            Err("unknown_window".to_string())
        );
        assert!(cx.cx.update(|cx| cx.has_active_drag()));
        assert_eq!(
            cx.cx
                .update(|cx| inject_gpui_input(&no_windows, (1, 7), exit(), cx)),
            Ok(())
        );
        assert!(!cx.cx.update(|cx| cx.has_active_drag()));
    }
}

#[cfg(all(test, feature = "real-gpui"))]
mod dialog_drop_tests {
    use super::{ElementNode, ElixirRoot, WindowState};
    use crate::runtime::RuntimeState;
    use std::sync::Arc;

    #[test]
    fn dropping_a_dialog_root_clears_its_input_values_without_touching_others() {
        let runtime = Arc::new(RuntimeState::new());
        {
            let mut values = runtime.input_values.lock().unwrap();
            values.insert("dialog-input".to_string(), "draft".to_string());
            values.insert("main-input".to_string(), "keep".to_string());
        }

        let window_state = Arc::new(WindowState::new(ElementNode::empty_root(), Vec::new()));
        let mut root = ElixirRoot::new(window_state, runtime.clone(), 1, false, false, false);
        root.inspect_layer = 1;
        root.tracked_input_ids.insert("dialog-input".to_string());
        drop(root);

        let values = runtime.input_values.lock().unwrap();
        assert!(!values.contains_key("dialog-input"));
        assert_eq!(values.get("main-input").map(String::as_str), Some("keep"));
    }
}
