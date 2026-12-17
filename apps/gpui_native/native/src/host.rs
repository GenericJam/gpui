use crate::WindowCommand;
use futures::channel::mpsc;
use std::{
    panic::{self, AssertUnwindSafe},
    sync::{mpsc as std_mpsc, Condvar, Mutex, PoisonError},
    time::{Duration, Instant},
};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(10);

/// Whether the application loop has returned: its thread runs no more GPUI code.
static STOPPED: Mutex<bool> = Mutex::new(false);
static STOPPED_CHANGED: Condvar = Condvar::new();

type StartupReply = std_mpsc::SyncSender<Result<(), &'static str>>;

pub(crate) fn start(
    commands: mpsc::UnboundedReceiver<WindowCommand>,
    command_tx: mpsc::UnboundedSender<WindowCommand>,
) -> Result<(), &'static str> {
    let (ready_tx, ready_rx) = std_mpsc::sync_channel(1);
    platform::start(commands, command_tx, ready_tx)?;

    match ready_rx.recv_timeout(STARTUP_TIMEOUT) {
        Ok(result) => result,
        Err(std_mpsc::RecvTimeoutError::Timeout) => Err("gpui_host_start_timeout"),
        Err(std_mpsc::RecvTimeoutError::Disconnected) => Err("gpui_host_start_failed"),
    }
}

fn run(
    commands: mpsc::UnboundedReceiver<WindowCommand>,
    command_tx: mpsc::UnboundedSender<WindowCommand>,
    ready: StartupReply,
) {
    let _ = panic::catch_unwind(AssertUnwindSafe(|| {
        crate::run_gpui(commands, command_tx, ready)
    }));

    *STOPPED.lock().unwrap_or_else(PoisonError::into_inner) = true;
    STOPPED_CHANGED.notify_all();
}

/// Ends the application loop from inside it (`WindowCommand::Quit`): `run` returns once the
/// command being handled is done.
pub(crate) fn quit(cx: &mut crate::gpui::App) {
    platform::quit(cx);
}

/// Waits up to `timeout`, in all, for the application loop to return and its thread to
/// finish. Returns whether they did.
pub(crate) fn await_stopped(timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    let stopped = STOPPED.lock().unwrap_or_else(PoisonError::into_inner);
    let stopped = *STOPPED_CHANGED
        .wait_timeout_while(stopped, timeout, |stopped| !*stopped)
        .unwrap_or_else(PoisonError::into_inner)
        .0;
    stopped && platform::join(deadline)
}

#[cfg(target_os = "macos")]
mod platform {
    use super::*;
    use std::{ffi::c_void, ptr};

    struct Startup {
        commands: mpsc::UnboundedReceiver<WindowCommand>,
        command_tx: mpsc::UnboundedSender<WindowCommand>,
        ready: StartupReply,
    }

    type MainThreadEntry = unsafe extern "C" fn(*mut c_void) -> *mut c_void;
    type StealMainThread = unsafe extern "C" fn(
        *mut std::ffi::c_char,
        *mut *mut c_void,
        MainThreadEntry,
        *mut c_void,
        *mut c_void,
    ) -> std::ffi::c_int;

    fn steal_main_thread() -> Result<StealMainThread, &'static str> {
        let symbol =
            unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"erl_drv_steal_main_thread".as_ptr()) };
        if symbol.is_null() {
            return Err("gpui_main_thread_bridge_unavailable");
        }

        Ok(unsafe { std::mem::transmute::<*mut c_void, StealMainThread>(symbol) })
    }

    pub(super) fn start(
        commands: mpsc::UnboundedReceiver<WindowCommand>,
        command_tx: mpsc::UnboundedSender<WindowCommand>,
        ready: StartupReply,
    ) -> Result<(), &'static str> {
        let startup = Box::new(Startup {
            commands,
            command_tx,
            ready,
        });
        let argument = Box::into_raw(startup).cast::<c_void>();
        let mut tid = ptr::null_mut();
        let mut name = b"gpui-application\0".to_vec();

        let steal_main_thread = steal_main_thread()?;
        let result = unsafe {
            steal_main_thread(
                name.as_mut_ptr().cast(),
                &mut tid,
                main_thread_entry,
                argument,
                ptr::null_mut(),
            )
        };

        if result == 0 {
            Ok(())
        } else {
            unsafe { drop(Box::from_raw(argument.cast::<Startup>())) };
            Err("gpui_main_thread_unavailable")
        }
    }

    unsafe extern "C" fn main_thread_entry(argument: *mut c_void) -> *mut c_void {
        let startup = unsafe { Box::from_raw(argument.cast::<Startup>()) };
        super::run(startup.commands, startup.command_tx, startup.ready);
        ptr::null_mut()
    }

    /// Stops `[NSApp run]` so GPUI's `run` returns and the main thread goes back to the
    /// runtime. GPUI's own quit (`terminate:`) would exit the process instead, with status 0.
    // objc's `msg_send!` checks a `cargo-clippy` feature.
    #[allow(unexpected_cfgs)]
    pub(super) fn quit(_cx: &mut crate::gpui::App) {
        use objc::{class, msg_send, runtime::Object, sel, sel_impl};

        #[repr(C)]
        struct NSPoint {
            x: f64,
            y: f64,
        }

        /// `NSEventTypeApplicationDefined`.
        const APPLICATION_DEFINED: usize = 15;
        let nil = ptr::null_mut::<Object>();

        unsafe {
            let app: *mut Object = msg_send![class!(NSApplication), sharedApplication];
            let _: () = msg_send![app, stop: nil];
            // `stop:` takes effect once the loop has handled an event; this one wakes it.
            let event: *mut Object = msg_send![
                class!(NSEvent),
                otherEventWithType: APPLICATION_DEFINED
                location: NSPoint { x: 0.0, y: 0.0 }
                modifierFlags: 0usize
                timestamp: 0.0f64
                windowNumber: 0isize
                context: nil
                subtype: 0i16
                data1: 0isize
                data2: 0isize
            ];
            let _: () = msg_send![app, postEvent: event atStart: objc::runtime::YES];
        }
    }

    /// The main thread belongs to the runtime: it is not joined, and back in the runtime's
    /// loop once `run` has returned.
    pub(super) fn join(_deadline: Instant) -> bool {
        true
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use super::*;
    use std::thread::JoinHandle;

    static THREAD: Mutex<Option<JoinHandle<()>>> = Mutex::new(None);

    pub(super) fn start(
        commands: mpsc::UnboundedReceiver<WindowCommand>,
        command_tx: mpsc::UnboundedSender<WindowCommand>,
        ready: StartupReply,
    ) -> Result<(), &'static str> {
        let thread = std::thread::Builder::new()
            .name("gpui-application".to_string())
            .spawn(move || super::run(commands, command_tx, ready))
            .map_err(|_error| "gpui_host_start_failed")?;
        *THREAD.lock().unwrap_or_else(PoisonError::into_inner) = Some(thread);
        Ok(())
    }

    pub(super) fn quit(cx: &mut crate::gpui::App) {
        cx.quit();
    }

    /// How often `join` looks whether the thread has finished.
    const JOIN_POLL: Duration = Duration::from_millis(1);

    /// Waits until `deadline` for the thread's last steps after `run` (its thread-local
    /// destructors) and joins it. Returns whether it finished; past the deadline the thread
    /// is left running.
    pub(super) fn join(deadline: Instant) -> bool {
        let mut thread = THREAD.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(handle) = thread.as_ref() else {
            return true;
        };
        // `JoinHandle` has no timed join.
        while !handle.is_finished() {
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(JOIN_POLL);
        }
        if let Some(handle) = thread.take() {
            let _ = handle.join();
        }
        true
    }
}
