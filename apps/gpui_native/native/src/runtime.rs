use crate::event::NativeEvent;
use std::sync::{Arc, Mutex};

#[cfg(feature = "real-gpui")]
use crate::WindowCommand;
#[cfg(feature = "real-gpui")]
use futures::channel::mpsc;
#[cfg(feature = "real-gpui")]
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
        OnceLock,
    },
};

#[cfg(feature = "real-gpui")]
type FocusBinding = (Option<String>, Option<String>);
#[cfg(feature = "real-gpui")]
type FocusBindingKey = (u64, String);

#[cfg(feature = "real-gpui")]
static NEXT_RUNTIME_ID: AtomicU64 = AtomicU64::new(1);
#[cfg(feature = "real-gpui")]
static GPUI_COMMANDS: OnceLock<mpsc::UnboundedSender<WindowCommand>> = OnceLock::new();

pub(crate) struct RuntimeState {
    pub(crate) events: Mutex<Vec<NativeEvent>>,
    #[cfg(feature = "components")]
    component_host: OnceLock<gpui_components::host::ComponentHost>,
    #[cfg(feature = "real-gpui")]
    pub(crate) resources: Mutex<HashMap<String, Arc<crate::gpui::RenderImage>>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) input_values: Mutex<HashMap<String, String>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_requests: Mutex<HashMap<(u64, String), u64>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_bindings: Mutex<HashMap<FocusBindingKey, FocusBinding>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_observers: Mutex<std::collections::HashSet<(u64, String)>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_handles: Mutex<HashMap<(u64, String), crate::gpui::FocusHandle>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) element_bounds: Mutex<HashMap<(u64, String), crate::event::ElementBoundsGeometry>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) item_drag_hover: Mutex<HashMap<u64, crate::element::item_drag::ItemDragHover>>,
    /// The drop target under the pointer in the mouse move being handled: nested targets
    /// each claim it, innermost last, and it is reported once the move is done.
    #[cfg(feature = "real-gpui")]
    pub(crate) item_drag_pending: Mutex<HashMap<u64, crate::element::item_drag::PendingHover>>,
    /// `phx-pointer` containers whose primary button is down, by (window, id).
    #[cfg(feature = "real-gpui")]
    pub(crate) pointer_held: Mutex<std::collections::HashMap<(u64, String), std::time::Instant>>,
    /// Layout recording for `GPUI.Inspector`.
    #[cfg(feature = "real-gpui")]
    pub(crate) inspector: crate::inspect::Inspector,
    /// The display's UI scale (`crate::ui_scale`), as `f32` bits.
    #[cfg(feature = "real-gpui")]
    ui_scale: AtomicU32,
}

pub(crate) type SharedRuntime = Arc<RuntimeState>;

impl RuntimeState {
    pub(crate) fn new() -> Self {
        Self {
            events: Mutex::new(Vec::new()),
            #[cfg(feature = "components")]
            component_host: OnceLock::new(),
            #[cfg(feature = "real-gpui")]
            resources: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            input_values: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_requests: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_bindings: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_observers: Mutex::new(std::collections::HashSet::new()),
            #[cfg(feature = "real-gpui")]
            focus_handles: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            element_bounds: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            item_drag_hover: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            item_drag_pending: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            pointer_held: Mutex::new(std::collections::HashMap::new()),
            #[cfg(feature = "real-gpui")]
            inspector: crate::inspect::Inspector::new(),
            #[cfg(feature = "real-gpui")]
            ui_scale: AtomicU32::new(crate::ui_scale::DEFAULT.to_bits()),
        }
    }

    #[cfg(feature = "components")]
    pub(crate) fn component_host(self: &Arc<Self>) -> &gpui_components::host::ComponentHost {
        self.component_host.get_or_init(|| {
            gpui_components::host::ComponentHost::new(Arc::new(
                crate::component_host::NifComponentEventSink::new(self.clone()),
            ))
        })
    }

    /// The display's UI scale: how much bigger than written its templates' lengths are.
    #[cfg(feature = "real-gpui")]
    pub(crate) fn ui_scale(&self) -> f32 {
        f32::from_bits(self.ui_scale.load(Ordering::Relaxed))
    }

    #[cfg(feature = "real-gpui")]
    pub(crate) fn set_ui_scale(&self, scale: f32) {
        self.ui_scale.store(scale.to_bits(), Ordering::Relaxed);
    }
}

pub struct RuntimeResource {
    pub(crate) state: SharedRuntime,
    #[cfg(feature = "real-gpui")]
    pub(crate) id: u64,
    #[cfg(feature = "real-gpui")]
    pub(crate) command_tx: mpsc::UnboundedSender<WindowCommand>,
    #[cfg(feature = "real-gpui")]
    pub(crate) stopped: AtomicBool,
}

#[rustler::resource_impl]
impl rustler::Resource for RuntimeResource {}

impl RuntimeResource {
    #[cfg(feature = "real-gpui")]
    pub(crate) fn new() -> Result<Self, &'static str> {
        Ok(Self {
            state: Arc::new(RuntimeState::new()),
            id: NEXT_RUNTIME_ID.fetch_add(1, Ordering::Relaxed),
            command_tx: gpui_command_sender()?,
            stopped: AtomicBool::new(false),
        })
    }

    #[cfg(not(feature = "real-gpui"))]
    pub(crate) fn new() -> Self {
        Self {
            state: Arc::new(RuntimeState::new()),
        }
    }
}

#[cfg(feature = "real-gpui")]
impl Drop for RuntimeResource {
    fn drop(&mut self) {
        if !self.stopped.swap(true, Ordering::AcqRel) {
            let _ = self
                .command_tx
                .unbounded_send(WindowCommand::ShutdownRuntime {
                    runtime_id: self.id,
                    reply: None,
                });
        }
    }
}

#[cfg(feature = "real-gpui")]
pub(crate) fn gpui_command_sender() -> Result<mpsc::UnboundedSender<WindowCommand>, &'static str> {
    if let Some(sender) = GPUI_COMMANDS.get() {
        return if sender.is_closed() {
            Err("gpui_runtime_stopped")
        } else {
            Ok(sender.clone())
        };
    }

    let (sender, receiver) = mpsc::unbounded();

    match GPUI_COMMANDS.set(sender.clone()) {
        Ok(()) => {
            crate::host::start(receiver, sender.clone())?;
            Ok(sender)
        }
        Err(_sender) => GPUI_COMMANDS
            .get()
            .filter(|sender| !sender.is_closed())
            .cloned()
            .ok_or("gpui_runtime_start_failed"),
    }
}

#[cfg(all(test, feature = "real-gpui"))]
mod tests {
    use super::*;

    #[test]
    fn dropping_runtime_requests_non_blocking_shutdown() {
        let (command_tx, mut commands) = mpsc::unbounded();
        let runtime = RuntimeResource {
            state: Arc::new(RuntimeState::new()),
            id: 42,
            command_tx,
            stopped: AtomicBool::new(false),
        };

        drop(runtime);

        match commands
            .try_recv()
            .expect("shutdown command should be queued")
        {
            WindowCommand::ShutdownRuntime {
                runtime_id: 42,
                reply: None,
            } => {}
            _other => panic!("unexpected runtime drop command"),
        }
    }
}
