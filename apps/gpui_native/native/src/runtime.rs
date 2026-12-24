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
    /// How many events were ever queued (an event's sequence number is the count after
    /// it), and how many of them the view has been given, under the `events` lock.
    event_sequence: std::sync::atomic::AtomicU64,
    delivered_events: std::sync::atomic::AtomicU64,
    #[cfg(feature = "components")]
    component_host: OnceLock<gpui_components::host::ComponentHost>,
    #[cfg(feature = "real-gpui")]
    pub(crate) resources: Mutex<HashMap<String, Arc<crate::gpui::RenderImage>>>,
    /// Open streamed image resources (`GPUI.Stream`), by resource id.
    #[cfg(feature = "real-gpui")]
    pub(crate) streams: Mutex<HashMap<String, Arc<crate::stream::Stream>>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) input_values: Mutex<HashMap<String, String>>,
    /// Each text field's `input_values` key and whether it is masked, by (window, element id).
    #[cfg(feature = "real-gpui")]
    pub(crate) text_fields: Mutex<HashMap<(u64, String), (String, bool)>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_requests: Mutex<HashMap<(u64, String), u64>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_bindings: Mutex<HashMap<FocusBindingKey, FocusBinding>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_observers: Mutex<std::collections::HashSet<(u64, String)>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) focus_handles: Mutex<HashMap<(u64, String), crate::gpui::FocusHandle>>,
    /// Controls made anew while focused whose new focus handle takes the focus over
    /// without a focus event (`install_focus_observers`).
    #[cfg(feature = "real-gpui")]
    pub(crate) refocusing: Mutex<std::collections::HashSet<(u64, String)>>,
    #[cfg(feature = "real-gpui")]
    pub(crate) element_bounds: Mutex<crate::element::event::BoundsCache>,
    #[cfg(feature = "real-gpui")]
    pub(crate) item_drag_hover: Mutex<HashMap<u64, crate::element::item_drag::ItemDragHover>>,
    /// The drop target under the pointer in the mouse move being handled: nested targets
    /// each claim it, innermost last, and it is reported once the move is done.
    #[cfg(feature = "real-gpui")]
    pub(crate) item_drag_pending: Mutex<HashMap<u64, crate::element::item_drag::PendingHover>>,
    /// `phx-pointer` containers whose primary button is down, by (window, id).
    #[cfg(feature = "real-gpui")]
    pub(crate) pointer_held: Mutex<std::collections::HashMap<(u64, String), std::time::Instant>>,
    /// `title` tooltips waiting or shown, by (window, element id).
    #[cfg(feature = "real-gpui")]
    pub(crate) tooltips: crate::element::tooltip::Tooltips,
    /// Each window's latest one-off announcement (`GPUI.Runtime.announce/4`).
    #[cfg(feature = "real-gpui")]
    pub(crate) announcements: crate::announce::Announcements,
    /// Layout recording for `GPUI.Inspector`.
    #[cfg(feature = "real-gpui")]
    pub(crate) inspector: crate::inspect::Inspector,
    /// Real platform input observed for `GPUI.Inspector.record_start`.
    #[cfg(feature = "real-gpui")]
    pub(crate) recorder: crate::record::Recorder,
    /// Each window's recent frame times, for `GPUI.Inspector.perf`.
    #[cfg(feature = "real-gpui")]
    pub(crate) frame_times: crate::perf::FrameTimes,
    /// The display's UI scale (`crate::ui_scale`), as `f32` bits.
    #[cfg(feature = "real-gpui")]
    ui_scale: AtomicU32,
}

pub(crate) type SharedRuntime = Arc<RuntimeState>;

impl RuntimeState {
    pub(crate) fn new() -> Self {
        Self {
            events: Mutex::new(Vec::new()),
            event_sequence: std::sync::atomic::AtomicU64::new(0),
            delivered_events: std::sync::atomic::AtomicU64::new(0),
            #[cfg(feature = "components")]
            component_host: OnceLock::new(),
            #[cfg(feature = "real-gpui")]
            resources: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            streams: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            input_values: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            text_fields: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_requests: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_bindings: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            focus_observers: Mutex::new(std::collections::HashSet::new()),
            #[cfg(feature = "real-gpui")]
            focus_handles: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            refocusing: Mutex::new(std::collections::HashSet::new()),
            #[cfg(feature = "real-gpui")]
            element_bounds: Mutex::new(crate::element::event::BoundsCache::default()),
            #[cfg(feature = "real-gpui")]
            item_drag_hover: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            item_drag_pending: Mutex::new(HashMap::new()),
            #[cfg(feature = "real-gpui")]
            pointer_held: Mutex::new(std::collections::HashMap::new()),
            #[cfg(feature = "real-gpui")]
            tooltips: crate::element::tooltip::Tooltips::default(),
            #[cfg(feature = "real-gpui")]
            announcements: crate::announce::Announcements::default(),
            #[cfg(feature = "real-gpui")]
            inspector: crate::inspect::Inspector::new(),
            #[cfg(feature = "real-gpui")]
            recorder: crate::record::Recorder::new(),
            #[cfg(feature = "real-gpui")]
            frame_times: crate::perf::FrameTimes::default(),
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

    /// The sequence number of an event just queued, `events` lock held.
    pub(crate) fn next_event_sequence(&self) -> u64 {
        self.event_sequence
            .fetch_add(1, std::sync::atomic::Ordering::AcqRel)
            + 1
    }

    /// Takes the queued events for the view. A tree the view renders after handling them
    /// has seen every event up to `delivered_events`.
    pub(crate) fn take_events(&self) -> Option<Vec<NativeEvent>> {
        let mut events = self.events.lock().ok()?;
        self.delivered_events.store(
            self.event_sequence
                .load(std::sync::atomic::Ordering::Acquire),
            std::sync::atomic::Ordering::Release,
        );
        Some(std::mem::take(&mut *events))
    }

    /// The sequence number of the last event the view has been given.
    pub(crate) fn delivered_events(&self) -> u64 {
        self.delivered_events
            .load(std::sync::atomic::Ordering::Acquire)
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
        // A display gone without stopping its runtime: its streams' decoders end and the
        // handles the app still holds refuse frames.
        crate::stream::close_all(&self.state);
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

/// How long a halting VM waits for GPUI to stop before it exits anyway.
#[cfg(all(feature = "real-gpui", unix))]
const SHUTDOWN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

/// Ends the GPUI application, if it started: closes every window, ends its loop and waits
/// up to `timeout` for its thread to finish. `None` when GPUI never started, otherwise
/// whether it stopped in time.
#[cfg(feature = "real-gpui")]
// Windows halts without it (`stop_gpui_on_halt`).
#[cfg_attr(not(unix), allow(dead_code))]
pub(crate) fn shutdown_gpui(timeout: std::time::Duration) -> Option<bool> {
    let sender = GPUI_COMMANDS.get()?;
    // Refused when the loop already ended; the wait below still sees it stopped.
    let _ = sender.unbounded_send(WindowCommand::Quit);
    Some(crate::host::await_stopped(timeout))
}

/// Stops GPUI (`shutdown_gpui`) when the VM halts with flushing (`System.stop/1`,
/// `System.halt/1`, the end of `mix test`), before its C exit handlers run: GPUI's thread
/// rendering while a graphics driver's exit handlers tear it down crashed the exit
/// (`segfault at 64` in gpui-application). `ERL_NIF_OPT_ON_HALT` (OTP 26) can only be set
/// while the library loads.
///
/// A GPUI still running when the wait ends is reported on stderr; with `GPUI_TRACE_HALT=1`
/// so is a GPUI that stopped, once its thread has finished.
///
/// Not on Windows: there the process exit ends GPUI's thread before any library's exit
/// handlers run, and the option isn't reachable (Rustler resolves NIF functions from a table
/// that stops at its NIF version).
#[cfg(all(feature = "real-gpui", unix))]
pub(crate) fn stop_gpui_on_halt(env: rustler::Env) {
    use std::ffi::{c_int, c_void};

    /// `ERL_NIF_OPT_ON_HALT`.
    const ON_HALT: c_int = 2;
    // Variadic: the option's argument follows it.
    type SetOption = unsafe extern "C" fn(*mut rustler::sys::ErlNifEnv, c_int, ...) -> c_int;
    type OnHalt = unsafe extern "C" fn(*mut c_void);

    unsafe extern "C" fn on_halt(_private_data: *mut c_void) {
        let started = std::time::Instant::now();
        let trace = std::env::var_os("GPUI_TRACE_HALT").is_some_and(|value| value == "1");
        match shutdown_gpui(SHUTDOWN_TIMEOUT) {
            Some(false) => eprintln!(
                "gpui: the application or its thread was still running {} s after the VM began halting",
                SHUTDOWN_TIMEOUT.as_secs()
            ),
            Some(true) if trace => eprintln!(
                "gpui: the application stopped and its thread finished {} ms after the VM began halting",
                started.elapsed().as_millis()
            ),
            Some(true) | None => {}
        }
    }

    let symbol = unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"enif_set_option".as_ptr()) };
    if symbol.is_null() {
        return;
    }
    let set_option = unsafe { std::mem::transmute::<*mut c_void, SetOption>(symbol) };
    unsafe { set_option(env.as_c_arg(), ON_HALT, on_halt as OnHalt) };
}

#[cfg(not(all(feature = "real-gpui", unix)))]
pub(crate) fn stop_gpui_on_halt(_env: rustler::Env) {}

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
