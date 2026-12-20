use std::sync::atomic::{AtomicBool, Ordering};

#[cfg(feature = "native-test")]
use crate::*;
#[cfg(feature = "native-test")]
use std::sync::Arc;

#[cfg(feature = "native-test")]
const COMMAND_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
#[cfg(feature = "native-test")]
const MAX_PENDING_COMMANDS: usize = 64;

/// Moves a simulated drag makes between press and release. A pointer reports a drag as many
/// moves: GPUI starts a drag (`on_drag`) on the first move past its threshold and reports
/// `on_drag_move` only on the moves after it, so a single move would press and release
/// without dragging anything.
#[cfg(feature = "native-test")]
const DRAG_STEPS: u16 = 8;

#[cfg(feature = "native-test")]
type TestCommandReply<T> = std::sync::mpsc::SyncSender<Result<T, String>>;

#[cfg(feature = "native-test")]
enum TestCommand {
    Render {
        tree: Box<ElementNode>,
        reply: TestCommandReply<()>,
    },
    Focus {
        component_id: String,
        reply: TestCommandReply<()>,
    },
    Click {
        element_id: &'static str,
        reply: TestCommandReply<()>,
    },
    Hover {
        element_id: &'static str,
        reply: TestCommandReply<()>,
    },
    ClickAt {
        x: f32,
        y: f32,
        reply: TestCommandReply<()>,
    },
    Drag {
        from_x: f32,
        from_y: f32,
        to_x: f32,
        to_y: f32,
        reply: TestCommandReply<()>,
    },
    Scroll {
        element_id: &'static str,
        delta_x: f32,
        delta_y: f32,
        reply: TestCommandReply<()>,
    },
    Input {
        text: String,
        reply: TestCommandReply<()>,
    },
    Resize {
        width: f32,
        height: f32,
        reply: TestCommandReply<()>,
    },
    Bounds {
        element_id: &'static str,
        reply: TestCommandReply<TestBounds>,
    },
    Idle {
        reply: TestCommandReply<()>,
    },
    Advance {
        milliseconds: u64,
        reply: TestCommandReply<()>,
    },
    Key {
        key: String,
        /// Auto-repeated key downs (the key held down) between each press and release.
        repeats: u32,
        reply: TestCommandReply<()>,
    },
    Events {
        reply: TestCommandReply<Vec<NativeEvent>>,
    },
    A11y {
        reply: TestCommandReply<Vec<TestA11yNode>>,
    },
    Stop {
        reply: Option<TestCommandReply<()>>,
    },
}

pub(crate) struct NativeTestSessionResource {
    #[cfg(feature = "native-test")]
    commands: std::sync::mpsc::SyncSender<TestCommand>,
    stopped: AtomicBool,
    #[cfg(feature = "native-test")]
    selector_names: std::sync::Mutex<std::collections::HashMap<String, &'static str>>,
}

#[rustler::resource_impl]
impl rustler::Resource for NativeTestSessionResource {}

impl Drop for NativeTestSessionResource {
    fn drop(&mut self) {
        if !self.stopped.swap(true, Ordering::AcqRel) {
            #[cfg(feature = "native-test")]
            let _ = self.commands.try_send(TestCommand::Stop { reply: None });
        }
    }
}

#[cfg(feature = "native-test")]
struct TestSession {
    runtime: SharedRuntime,
    view: gpui::Entity<ElixirRoot>,
    context: gpui::VisualTestContext,
    /// A simulated screen reader is connected: every frame builds the accessibility tree.
    a11y_active: bool,
}

/// One node of the window's accessibility tree as the platform adapters (and through them
/// screen readers) get it, read with AccessKit's own consumer: the name is the one a
/// screen reader announces (a button's comes from the text inside it). `parent` is the
/// index of the parent node in the list (none for the window's top-level nodes).
#[cfg(feature = "native-test")]
#[derive(Clone, Debug, NifMap)]
pub(crate) struct TestA11yNode {
    pub(crate) parent: Option<u32>,
    pub(crate) role: String,
    pub(crate) name: Option<String>,
    pub(crate) value: Option<String>,
    pub(crate) description: Option<String>,
    /// The element's GPUI id (AccessKit's author id).
    pub(crate) id: Option<String>,
    pub(crate) focused: bool,
    /// `"true"`, `"false"` or `"mixed"` for a checkable node.
    pub(crate) checked: Option<String>,
    pub(crate) selected: Option<bool>,
    pub(crate) expanded: Option<bool>,
    pub(crate) disabled: bool,
    /// A text field that takes more than one line.
    pub(crate) multiline: bool,
    /// `"polite"` or `"assertive"` on a live region itself.
    pub(crate) live: Option<String>,
    /// The node's AccessKit id, which GPUI derives from the element's id path: the same
    /// from frame to frame while the element stays where it is, and unique in the window.
    /// (`GPUI.Test.Accessible` leaves it out; tests of node identity read it.)
    pub(crate) node_id: u64,
}

#[cfg(feature = "native-test")]
#[derive(Clone, Copy)]
pub(crate) struct TestBounds {
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) width: f64,
    pub(crate) height: f64,
}

#[cfg(feature = "native-test")]
fn execute<T>(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    build: impl FnOnce(TestCommandReply<T>) -> TestCommand,
) -> Result<T, String> {
    if session.stopped.load(Ordering::Acquire) {
        return Err("native_test_worker_stopped".to_string());
    }

    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    session.commands.try_send(build(reply)).map_err(|error| {
        if matches!(error, std::sync::mpsc::TrySendError::Full(_)) {
            "native_test_busy".to_string()
        } else {
            session.stopped.store(true, Ordering::Release);
            "native_test_worker_stopped".to_string()
        }
    })?;

    receiver.recv_timeout(COMMAND_TIMEOUT).map_err(|error| {
        if matches!(error, std::sync::mpsc::RecvTimeoutError::Disconnected) {
            session.stopped.store(true, Ordering::Release);
            "native_test_worker_stopped".to_string()
        } else {
            "native_test_timeout".to_string()
        }
    })?
}

#[cfg(feature = "native-test")]
fn selector(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    element_id: String,
) -> Result<&'static str, String> {
    let mut names = session
        .selector_names
        .lock()
        .map_err(|_| "native_test_lock_failed".to_string())?;
    Ok(*names
        .entry(element_id.clone())
        .or_insert_with(|| Box::leak(element_id.into_boxed_str())))
}

#[cfg(feature = "native-test")]
fn initialize(
    width: f32,
    height: f32,
    commands: Vec<CommandBinding>,
    release_focus: bool,
) -> TestSession {
    let mut app = gpui::TestAppContext::single();
    app.update(gpui_component::init);
    // The primitive text input's keys, as the runtime binds them.
    app.update(crate::bind_input_keys);
    let runtime = Arc::new(crate::runtime::RuntimeState::new());
    let state = Arc::new(
        crate::WindowState::new(ElementNode::empty_root(), commands)
            .with_release_focus(release_focus),
    );
    let runtime_for_view = runtime.clone();
    let view_slot = std::rc::Rc::new(std::cell::RefCell::new(None));
    let view_for_window = view_slot.clone();
    let (_root, context) = app.add_window_view(move |window, cx| {
        use gpui::AppContext as _;

        let view = cx.new(|_cx| ElixirRoot::new(state, runtime_for_view, 1, false, false, false));
        *view_for_window.borrow_mut() = Some(view.clone());
        gpui_component::Root::new(view, window, cx)
    });
    let view = view_slot
        .borrow_mut()
        .take()
        .expect("native test window should install the Elixir view");
    // An active window, as on a desktop: GPUI reports focus changes (phx-focus /
    // phx-blur) only inside the active window.
    context.update(|window, _cx| window.activate_window());
    context.run_until_parked();
    // The window itself takes the session's size (a test window opens at the test
    // display's size): every later frame, and anything `w-full`, is laid out in it.
    let size = gpui::size(gpui::px(width), gpui::px(height));
    context.simulate_resize(size);
    context.run_until_parked();
    let mut context = context.clone();
    redraw(&mut context);

    TestSession {
        runtime,
        view,
        context: context.clone(),
        a11y_active: false,
    }
}

/// The window's accessibility tree as a list in tree order (each node after its parent),
/// filtered with AccessKit's `common_filter` so internal `Role::TextRun` nodes and hidden
/// or generic-container nodes match what platform adapters expose to screen readers.
#[cfg(feature = "native-test")]
fn accessibility_nodes(update: gpui::accesskit::TreeUpdate) -> Vec<TestA11yNode> {
    let tree = accesskit_consumer::Tree::new(update, true);
    let mut nodes = Vec::new();
    for child in tree
        .state()
        .root()
        .filtered_children(accesskit_consumer::common_filter)
    {
        push_accessibility_node(child, None, &mut nodes);
    }
    nodes
}

#[cfg(feature = "native-test")]
fn push_accessibility_node(
    node: accesskit_consumer::Node<'_>,
    parent: Option<u32>,
    nodes: &mut Vec<TestA11yNode>,
) {
    use gpui::accesskit::{Live, Role, Toggled};

    let role = node.role();
    let mut name = node.label();
    let mut value = node.value();
    // A run of text (a label made of its text) reads as that text.
    let role_name = match role {
        Role::Label if name.is_none() => {
            name = value.take();
            "text".to_string()
        }
        Role::Button => "button".to_string(),
        Role::CheckBox => "checkbox".to_string(),
        Role::ListItem => "listitem".to_string(),
        Role::ProgressIndicator => "progress".to_string(),
        Role::RadioButton => "radio".to_string(),
        Role::TabList => "tablist".to_string(),
        Role::TabPanel => "tabpanel".to_string(),
        Role::TextInput | Role::MultilineTextInput => "textbox".to_string(),
        Role::TreeItem => "treeitem".to_string(),
        other => format!("{other:?}").to_lowercase(),
    };
    let index = nodes.len() as u32;
    nodes.push(TestA11yNode {
        parent,
        role: role_name,
        name,
        value,
        description: node.description(),
        id: node.author_id().map(str::to_string),
        focused: node.is_focused(),
        checked: node.toggled().map(|toggled| {
            match toggled {
                Toggled::True => "true",
                Toggled::False => "false",
                Toggled::Mixed => "mixed",
            }
            .to_string()
        }),
        selected: node.is_selected(),
        expanded: node.data().is_expanded(),
        disabled: node.is_disabled(),
        multiline: role == Role::MultilineTextInput,
        live: match node.data().live() {
            Some(Live::Polite) => Some("polite".to_string()),
            Some(Live::Assertive) => Some("assertive".to_string()),
            _ => None,
        },
        node_id: node.locate().0 .0,
    });
    for child in node.filtered_children(accesskit_consumer::common_filter) {
        push_accessibility_node(child, Some(index), nodes);
    }
}

/// Has the window draw its root view, as a frame on a desktop would. (Drawing the root by
/// hand as well, with `VisualTestContext::draw`, left overlays such as an open select's
/// list pointing into a frame arena GPUI had already cleared: a crash on the next frame.)
#[cfg(feature = "native-test")]
fn redraw(context: &mut gpui::VisualTestContext) {
    context.update(|window, _cx| window.refresh());
    context.run_until_parked();
}

#[cfg(feature = "native-test")]
fn draw_root(session: &mut TestSession) {
    redraw(&mut session.context);
}

#[cfg(feature = "native-test")]
fn target_bounds(
    context: &mut gpui::VisualTestContext,
    element_id: &'static str,
) -> Result<gpui::Bounds<gpui::Pixels>, String> {
    context
        .debug_bounds(element_id)
        .ok_or_else(|| "unknown_native_test_target".to_string())
}

#[cfg(feature = "native-test")]
pub(crate) fn start(
    width: f32,
    height: f32,
    window_commands: Vec<(String, String, bool, bool)>,
    release_focus: bool,
) -> Result<NativeTestSessionResource, String> {
    let window_commands = crate::nif::validate_window_commands(window_commands)
        .map_err(|_| "invalid_window_commands".to_string())?;
    let (commands, receiver) = std::sync::mpsc::sync_channel(MAX_PENDING_COMMANDS);
    let (ready, readiness) = std::sync::mpsc::sync_channel(1);

    std::thread::Builder::new()
        .name("gpui-native-test".to_string())
        .stack_size(crate::decode::TREE_STACK_SIZE)
        .spawn(move || {
            let ready_after_panic = ready.clone();
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let session = initialize(width, height, window_commands, release_focus);
                let _ = ready.send(Ok(()));
                run_initialized(session, receiver);
            }));
            if result.is_err() {
                let _ = ready_after_panic.send(Err("native_test_worker_stopped".to_string()));
            }
        })
        .map_err(|_| "native_test_worker_start_failed".to_string())?;

    readiness
        .recv_timeout(COMMAND_TIMEOUT)
        .map_err(|_| "native_test_worker_start_failed".to_string())??;

    Ok(NativeTestSessionResource {
        commands,
        stopped: AtomicBool::new(false),
        selector_names: std::sync::Mutex::new(std::collections::HashMap::new()),
    })
}

#[cfg(feature = "native-test")]
fn run_initialized(mut session: TestSession, receiver: std::sync::mpsc::Receiver<TestCommand>) {
    while let Ok(command) = receiver.recv() {
        if handle_command(&mut session, command) {
            break;
        }
    }
}

#[cfg(feature = "native-test")]
fn handle_command(session: &mut TestSession, command: TestCommand) -> bool {
    match command {
        TestCommand::Stop { reply } => {
            if let Some(reply) = reply {
                let _ = reply.send(Ok(()));
            }
            true
        }
        command => {
            handle_non_stop_command(session, command);
            false
        }
    }
}

#[cfg(feature = "native-test")]
fn handle_non_stop_command(session: &mut TestSession, command: TestCommand) {
    // Reuse the same interpreter by handling every non-stop command directly.
    match command {
        TestCommand::Render { tree, reply } => {
            let view = session.view.clone();
            let acknowledged_events = session.runtime.delivered_events();
            view.update(&mut session.context.cx, |root, cx| {
                root.window_state.replace_tree(*tree, acknowledged_events);
                cx.notify();
            });
            session.context.run_until_parked();
            draw_root(session);
            session.context.run_until_parked();
            let _ = reply.send(Ok(()));
        }
        TestCommand::Focus {
            component_id,
            reply,
        } => {
            let view = session.view.clone();
            let result = session.context.update(|window, cx| {
                let focus = view.update(cx, |root, _cx| {
                    root.runtime
                        .focus_handles
                        .lock()
                        .ok()
                        .and_then(|handles| handles.get(&(1, component_id)).cloned())
                });
                focus
                    .ok_or_else(|| "unknown_focus_target".to_string())
                    .map(|focus| focus.focus(window, cx))
            });
            let _ = reply.send(result);
        }
        TestCommand::Click { element_id, reply } => {
            let result = target_bounds(&mut session.context, element_id).map(|bounds| {
                session
                    .context
                    .simulate_click(bounds.center(), gpui::Modifiers::default());
            });
            let _ = reply.send(result);
        }
        TestCommand::Hover { element_id, reply } => {
            let result = target_bounds(&mut session.context, element_id).map(|bounds| {
                session.context.simulate_mouse_move(
                    bounds.center(),
                    None,
                    gpui::Modifiers::default(),
                );
                session.context.run_until_parked();
            });
            let _ = reply.send(result);
        }
        TestCommand::ClickAt { x, y, reply } => {
            session.context.simulate_click(
                gpui::point(gpui::px(x), gpui::px(y)),
                gpui::Modifiers::default(),
            );
            let _ = reply.send(Ok(()));
        }
        TestCommand::Drag {
            from_x,
            from_y,
            to_x,
            to_y,
            reply,
        } => {
            let start = gpui::point(gpui::px(from_x), gpui::px(from_y));
            let end = gpui::point(gpui::px(to_x), gpui::px(to_y));
            session
                .context
                .simulate_mouse_move(start, None, gpui::Modifiers::default());
            session.context.simulate_mouse_down(
                start,
                gpui::MouseButton::Left,
                gpui::Modifiers::default(),
            );
            for step in 1..=DRAG_STEPS {
                let progress = f32::from(step) / f32::from(DRAG_STEPS);
                session.context.simulate_mouse_move(
                    start + (end - start) * progress,
                    Some(gpui::MouseButton::Left),
                    gpui::Modifiers::default(),
                );
            }
            session.context.simulate_mouse_up(
                end,
                gpui::MouseButton::Left,
                gpui::Modifiers::default(),
            );
            session.context.run_until_parked();
            let _ = reply.send(Ok(()));
        }
        TestCommand::Scroll {
            element_id,
            delta_x,
            delta_y,
            reply,
        } => {
            let result = target_bounds(&mut session.context, element_id).map(|bounds| {
                session.context.simulate_event(gpui::ScrollWheelEvent {
                    position: bounds.center(),
                    delta: gpui::ScrollDelta::Pixels(gpui::point(
                        gpui::px(delta_x),
                        gpui::px(delta_y),
                    )),
                    modifiers: gpui::Modifiers::default(),
                    touch_phase: gpui::TouchPhase::Moved,
                });
                session.context.run_until_parked();
            });
            let _ = reply.send(result);
        }
        TestCommand::Input { text, reply } => {
            session.context.simulate_input(&text);
            let _ = reply.send(Ok(()));
        }
        TestCommand::Resize {
            width,
            height,
            reply,
        } => {
            session
                .context
                .simulate_resize(gpui::size(gpui::px(width), gpui::px(height)));
            session.context.run_until_parked();
            let _ = reply.send(Ok(()));
        }
        TestCommand::Bounds { element_id, reply } => {
            let result = target_bounds(&mut session.context, element_id).map(|bounds| TestBounds {
                x: f32::from(bounds.origin.x) as f64,
                y: f32::from(bounds.origin.y) as f64,
                width: f32::from(bounds.size.width) as f64,
                height: f32::from(bounds.size.height) as f64,
            });
            let _ = reply.send(result);
        }
        TestCommand::Idle { reply } => {
            session.context.run_until_parked();
            draw_root(session);
            session.context.run_until_parked();
            let _ = reply.send(Ok(()));
        }
        TestCommand::Advance {
            milliseconds,
            reply,
        } => {
            session
                .context
                .cx
                .executor()
                .advance_clock(std::time::Duration::from_millis(milliseconds));
            session.context.run_until_parked();
            let _ = reply.send(Ok(()));
        }
        TestCommand::Key {
            key,
            repeats,
            reply,
        } => {
            // Each keystroke is pressed and released, as a keyboard does: a focused
            // button activates on the release of Enter or Space. A key held down repeats
            // its key down (`is_held`) until the release, as the OS's auto-repeat does.
            for stroke in key.split(' ') {
                session.context.simulate_keystrokes(stroke);
                if let Ok(keystroke) = gpui::Keystroke::parse(stroke) {
                    for _ in 0..repeats {
                        let held = keystroke.clone();
                        session.context.update(|window, cx| {
                            window.dispatch_key_down(held, true, cx);
                        });
                        session.context.run_until_parked();
                    }
                    session
                        .context
                        .simulate_event(gpui::KeyUpEvent { keystroke });
                }
            }
            let _ = reply.send(Ok(()));
        }
        TestCommand::Events { reply } => {
            let result = session
                .runtime
                .take_events()
                .ok_or_else(|| "native_test_lock_failed".to_string());
            let _ = reply.send(result);
        }
        TestCommand::A11y { reply } => {
            if !session.a11y_active {
                session.a11y_active = session.context.simulate_a11y_activation();
            }
            draw_root(session);
            let result = session
                .context
                .a11y_tree()
                .filter(|_tree| session.a11y_active)
                .map(accessibility_nodes)
                .ok_or_else(|| "accessibility_unavailable".to_string());
            let _ = reply.send(result);
        }
        TestCommand::Stop { .. } => unreachable!(),
    }
}

#[cfg(feature = "native-test")]
pub(crate) fn render(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    tree: ElementNode,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::Render {
        tree: Box::new(tree),
        reply,
    })
}
#[cfg(feature = "native-test")]
pub(crate) fn focus(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    component_id: String,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::Focus {
        component_id,
        reply,
    })
}
#[cfg(feature = "native-test")]
pub(crate) fn click(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    element_id: String,
) -> Result<(), String> {
    let element_id = selector(session, element_id)?;
    execute(session, |reply| TestCommand::Click { element_id, reply })
}
#[cfg(feature = "native-test")]
pub(crate) fn hover(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    element_id: String,
) -> Result<(), String> {
    let element_id = selector(session, element_id)?;
    execute(session, |reply| TestCommand::Hover { element_id, reply })
}
#[cfg(feature = "native-test")]
pub(crate) fn click_at(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    x: f32,
    y: f32,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::ClickAt { x, y, reply })
}
#[cfg(feature = "native-test")]
pub(crate) fn drag(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    from_x: f32,
    from_y: f32,
    to_x: f32,
    to_y: f32,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::Drag {
        from_x,
        from_y,
        to_x,
        to_y,
        reply,
    })
}
#[cfg(feature = "native-test")]
pub(crate) fn scroll(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    element_id: String,
    delta_x: f32,
    delta_y: f32,
) -> Result<(), String> {
    let element_id = selector(session, element_id)?;
    execute(session, |reply| TestCommand::Scroll {
        element_id,
        delta_x,
        delta_y,
        reply,
    })
}
#[cfg(feature = "native-test")]
pub(crate) fn input(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    text: String,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::Input { text, reply })
}
#[cfg(feature = "native-test")]
pub(crate) fn resize(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    width: f32,
    height: f32,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::Resize {
        width,
        height,
        reply,
    })
}
#[cfg(feature = "native-test")]
pub(crate) fn bounds(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    element_id: String,
) -> Result<TestBounds, String> {
    let element_id = selector(session, element_id)?;
    execute(session, |reply| TestCommand::Bounds { element_id, reply })
}
#[cfg(feature = "native-test")]
pub(crate) fn idle(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::Idle { reply })
}
#[cfg(feature = "native-test")]
pub(crate) fn advance(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    milliseconds: u64,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::Advance {
        milliseconds,
        reply,
    })
}
#[cfg(feature = "native-test")]
pub(crate) fn key(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
    key: String,
    repeats: u32,
) -> Result<(), String> {
    execute(session, |reply| TestCommand::Key {
        key,
        repeats,
        reply,
    })
}
#[cfg(feature = "native-test")]
pub(crate) fn events(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
) -> Result<Vec<NativeEvent>, String> {
    execute(session, |reply| TestCommand::Events { reply })
}
#[cfg(feature = "native-test")]
pub(crate) fn accessibility(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
) -> Result<Vec<TestA11yNode>, String> {
    execute(session, |reply| TestCommand::A11y { reply })
}
#[cfg(feature = "native-test")]
pub(crate) fn stop(
    session: &rustler::ResourceArc<NativeTestSessionResource>,
) -> Result<(), String> {
    if session.stopped.swap(true, Ordering::AcqRel) {
        return Ok(());
    }
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    session
        .commands
        .try_send(TestCommand::Stop { reply: Some(reply) })
        .map_err(|_| "native_test_worker_stopped".to_string())?;
    receiver
        .recv_timeout(COMMAND_TIMEOUT)
        .map_err(|_| "native_test_worker_stopped".to_string())?
}
