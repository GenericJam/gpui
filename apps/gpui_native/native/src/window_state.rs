//! Window states: whether a window is minimized, maximized (zoomed) or fullscreen, the
//! display it is on and its scale factor; read for `GPUI.Inspector.windows` and the views'
//! `handle_window_event(:state, ...)`, and changed for the inspector's window actions
//! (`minimize`, `restore`, `maximize`, `unmaximize`, `fullscreen`, `move_window`) and its
//! display scale simulation (`display_scale`).
//!
//! Changes go through the platform window as the window system's own do: GPUI's
//! `minimize_window`, `zoom_window` and `toggle_fullscreen` (macOS `miniaturize:`, `zoom:`,
//! `toggleFullScreen:`; Windows `ShowWindow`; X11 requests to the window manager; Wayland
//! `xdg_toplevel` requests), and what GPUI has no call for: restoring a minimized window
//! (macOS `deminiaturize:`, Windows `SW_RESTORE`, X11 `_NET_ACTIVE_WINDOW`; Wayland has no
//! request for it, so an activation request stands in, which compositors may ignore) and
//! moving one (macOS `setFrameTopLeftPoint:`, Windows `SetWindowPos`, X11
//! `ConfigureWindow`; a Wayland client can't place its windows). Headless windows
//! (`crate::headless`) are never on screen: their minimized, maximized and fullscreen
//! states are simulated there.
//!
//! The display scale simulation makes the platform report another scale factor for every
//! window, as when a window moves to a display of another DPI, without touching the
//! operating system's setting: on macOS the app's `NSScreen`s answer `backingScaleFactor`
//! with it and each window's view hears `viewDidChangeBackingProperties`; on Windows each
//! window gets the `WM_DPICHANGED` the system sends; on X11 and Wayland gpui_linux's
//! windows take it (`gpui_linux::simulate_scale_factor`, a patch in compat/gpui_linux).
//! GPUI then lays out, rasterises and draws at the new scale, and the window's content
//! keeps its size in points.

use crate::gpui;
use std::sync::{Mutex, PoisonError};

/// What the window system does to a window at the inspector's request.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum WindowOp {
    Minimize,
    Restore,
    Maximize(bool),
    Fullscreen(bool),
    /// The window's top-left corner to `(x, y)`, in the screen points `windows` reports
    /// (its `screen` and the displays' bounds).
    Place {
        x: f32,
        y: f32,
    },
    /// Every display's scale factor as the app sees it; `None`: the platform's again.
    DisplayScale(Option<f32>),
}

/// A window's state as the window system reports it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct WindowState {
    /// `None` where the platform doesn't say (Wayland).
    pub(crate) minimized: Option<bool>,
    pub(crate) maximized: bool,
    pub(crate) fullscreen: bool,
    /// The GPUI id of the display the window is on.
    pub(crate) display: Option<u64>,
    pub(crate) scale: f32,
}

/// The largest scale `display_scale` simulates.
const MAX_SCALE: f32 = 8.0;

/// The scale factor `display_scale` put in the platform's place, until it is given `None`.
static SIMULATED_SCALE: Mutex<Option<f32>> = Mutex::new(None);

/// The scale factor simulated for every display, if one is.
pub(crate) fn simulated_scale() -> Option<f32> {
    *SIMULATED_SCALE
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
}

pub(crate) fn state(window: &gpui::Window, cx: &gpui::App) -> WindowState {
    let simulated = crate::headless::state(window.window_handle().window_id());
    WindowState {
        minimized: match simulated {
            Some(state) => Some(state.minimized),
            None => platform::minimized(window),
        },
        maximized: match simulated {
            Some(state) => state.maximized,
            None => platform::maximized(window),
        },
        fullscreen: match simulated {
            Some(state) => state.fullscreen,
            None => platform::fullscreen(window),
        },
        display: window.display(cx).map(|display| u64::from(display.id())),
        scale: window.scale_factor(),
    }
}

/// Does `op` to `window`. Most changes take effect on a later turn of the main loop, as
/// the platform reports them; `state` reads the outcome.
pub(crate) fn apply(
    window: &mut gpui::Window,
    cx: &mut gpui::App,
    op: WindowOp,
) -> Result<(), String> {
    let id = window.window_handle().window_id();
    if crate::headless::state(id).is_some() {
        match op {
            WindowOp::Minimize => return crate::headless::set_minimized(id, true),
            WindowOp::Restore => return crate::headless::set_minimized(id, false),
            WindowOp::Maximize(on) => return crate::headless::set_maximized(window, cx, on),
            WindowOp::Fullscreen(on) => return crate::headless::set_fullscreen(window, cx, on),
            WindowOp::Place { .. } | WindowOp::DisplayScale(_) => {}
        }
    }
    match op {
        WindowOp::Minimize => window.minimize_window(),
        WindowOp::Restore => platform::restore(window, cx)?,
        WindowOp::Maximize(on) => {
            if platform::maximized(window) != on {
                window.zoom_window();
            }
        }
        WindowOp::Fullscreen(on) => {
            if platform::fullscreen(window) != on {
                platform::toggle_fullscreen(window);
            }
        }
        WindowOp::Place { x, y } => platform::place(window, cx, x, y)?,
        WindowOp::DisplayScale(scale) => simulate_scale(cx, scale)?,
    }
    Ok(())
}

fn simulate_scale(cx: &mut gpui::App, scale: Option<f32>) -> Result<(), String> {
    if let Some(scale) = scale {
        if !(scale.is_finite() && scale > 0.0 && scale <= MAX_SCALE) {
            return Err(format!(
                "a display scale is a number above 0 and at most {MAX_SCALE}, got: {scale}"
            ));
        }
    }
    *SIMULATED_SCALE
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = scale;
    platform::simulate_scale(cx, scale);
    Ok(())
}

/// A window the app opens while a scale is simulated takes it too.
pub(crate) fn opened(window: &gpui::Window, cx: &mut gpui::App) {
    if simulated_scale().is_some() {
        platform::opened(window, cx);
    }
}

/// Runs `per_window` on each of the app's windows on a later turn of the main loop, outside
/// any update of the app: what it calls reports back to GPUI as the platform does, which
/// updates the app. `native` reads what it needs from each window first.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn each_window_later<T: 'static>(
    cx: &mut gpui::App,
    native: fn(&gpui::Window) -> Option<T>,
    per_window: impl Fn(T) + 'static,
) {
    cx.spawn(async move |cx| {
        let handles = cx.update(|cx| cx.windows());
        for handle in handles {
            if let Ok(Some(value)) = handle.update(cx, |_root, window, _cx| native(window)) {
                per_window(value);
            }
        }
    })
    .detach();
}

#[cfg(target_os = "macos")]
mod platform {
    use crate::gpui;
    use objc::{
        class,
        declare::ClassDecl,
        msg_send,
        runtime::{Class, Object, Sel, BOOL, NO},
        sel, sel_impl,
    };
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NSPoint {
        x: f64,
        y: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NSSize {
        width: f64,
        height: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NSRect {
        origin: NSPoint,
        size: NSSize,
    }

    extern "C" {
        fn object_setClass(object: *mut Object, class: *const Class) -> *const Class;
    }

    /// The prefix of the `NSScreen` subclasses that answer `backingScaleFactor` with the
    /// simulated scale.
    const SCALED_SCREEN: &str = "GPUIElixirScaledScreen";

    fn ns_view(window: &gpui::Window) -> Option<*mut Object> {
        match HasWindowHandle::window_handle(window).ok()?.as_raw() {
            RawWindowHandle::AppKit(handle) => Some(handle.ns_view.as_ptr() as *mut Object),
            _ => None,
        }
    }

    fn ns_window(window: &gpui::Window) -> Option<*mut Object> {
        let view = ns_view(window)?;
        // SAFETY: on the main thread with the window open (`window` is borrowed).
        let ns_window: *mut Object = unsafe { msg_send![view, window] };
        (!ns_window.is_null()).then_some(ns_window)
    }

    pub(super) fn minimized(window: &gpui::Window) -> Option<bool> {
        let ns_window = ns_window(window)?;
        // SAFETY: a BOOL getter of an open NSWindow, on the main thread.
        let minimized: BOOL = unsafe { msg_send![ns_window, isMiniaturized] };
        Some(minimized != NO)
    }

    /// `isZoomed`: GPUI's `is_maximized` compares the window's size with its screen's.
    pub(super) fn maximized(window: &gpui::Window) -> bool {
        let Some(ns_window) = ns_window(window) else {
            return window.is_maximized();
        };
        // SAFETY: as `minimized`.
        let zoomed: BOOL = unsafe { msg_send![ns_window, isZoomed] };
        zoomed != NO
    }

    /// How long a fullscreen transition is waited for at most: one AppKit doesn't finish
    /// (it failed, or the window closed) is over by then.
    const TRANSITION_LIMIT: std::time::Duration = std::time::Duration::from_secs(5);

    thread_local! {
        /// The windows (`NSWindow` addresses) in a fullscreen transition the inspector
        /// started, with whether each was fullscreen before it and when it started.
        static TRANSITIONS: std::cell::RefCell<std::collections::HashMap<usize, (bool, std::time::Instant)>> =
            std::cell::RefCell::default();
        /// The object hearing AppKit's end of the transitions (`transition_ended`), and the
        /// windows it listens to.
        static OBSERVER: std::cell::RefCell<Option<(usize, std::collections::HashSet<usize>)>> =
            const { std::cell::RefCell::new(None) };
    }

    /// The window's style says fullscreen from the start of AppKit's transition into it,
    /// and AppKit ignores a change while one is under way: until the transition ends the
    /// window still reads as it was, so the inspector waits for the end.
    pub(super) fn fullscreen(window: &gpui::Window) -> bool {
        let started = ns_window(window).and_then(|ns_window| {
            TRANSITIONS.with_borrow_mut(|transitions| {
                let key = ns_window as usize;
                match transitions.get(&key) {
                    Some((from, at)) if at.elapsed() < TRANSITION_LIMIT => Some(*from),
                    Some(_expired) => {
                        transitions.remove(&key);
                        None
                    }
                    None => None,
                }
            })
        });
        started.unwrap_or_else(|| window.is_fullscreen())
    }

    pub(super) fn toggle_fullscreen(window: &gpui::Window) {
        if let Some(ns_window) = ns_window(window) {
            observe_transitions(ns_window);
            let from = window.is_fullscreen();
            TRANSITIONS.with_borrow_mut(|transitions| {
                transitions.insert(ns_window as usize, (from, std::time::Instant::now()))
            });
        }
        window.toggle_fullscreen();
    }

    /// `windowDidEnterFullScreen` / `windowDidExitFullScreen`: the transition is over.
    extern "C" fn transition_ended(_this: &Object, _selector: Sel, notification: *mut Object) {
        // SAFETY: an NSNotification, whose object is the NSWindow it is about.
        let window: *mut Object = unsafe { msg_send![notification, object] };
        TRANSITIONS.with_borrow_mut(|transitions| transitions.remove(&(window as usize)));
    }

    /// Has the observer hear `ns_window`'s fullscreen transitions end.
    fn observe_transitions(ns_window: *mut Object) {
        OBSERVER.with_borrow_mut(|observer| {
            let (instance, windows) =
                observer.get_or_insert_with(|| (new_observer(), Default::default()));
            if !windows.insert(ns_window as usize) {
                return;
            }
            // SAFETY: on the main thread; the observer lives as long as the process, and
            // notification names are NSStrings.
            unsafe {
                let center: *mut Object = msg_send![class!(NSNotificationCenter), defaultCenter];
                for name in [
                    c"NSWindowDidEnterFullScreenNotification",
                    c"NSWindowDidExitFullScreenNotification",
                ] {
                    let name: *mut Object =
                        msg_send![class!(NSString), stringWithUTF8String: name.as_ptr()];
                    let _: () = msg_send![center, addObserver: *instance as *mut Object
                        selector: sel!(transitionEnded:)
                        name: name
                        object: ns_window];
                }
            }
        });
    }

    fn new_observer() -> usize {
        const NAME: &str = "GPUIElixirFullScreenObserver";
        let class = Class::get(NAME).unwrap_or_else(|| {
            let mut declaration = ClassDecl::new(NAME, class!(NSObject))
                .expect("the fullscreen observer class is declared once");
            // SAFETY: a notification observer's method, `-(void)transitionEnded:(id)`.
            unsafe {
                declaration.add_method(
                    sel!(transitionEnded:),
                    transition_ended as extern "C" fn(&Object, Sel, *mut Object),
                );
            }
            declaration.register()
        });
        // SAFETY: a new instance of an NSObject subclass, kept for the process's life.
        let instance: *mut Object = unsafe { msg_send![class, new] };
        instance as usize
    }

    /// Done once the update calling this is over: AppKit tells GPUI of the change at once.
    fn later(window: &gpui::Window, cx: &mut gpui::App, work: impl FnOnce(*mut Object) + 'static) {
        let Some(ns_window) = ns_window(window) else {
            return;
        };
        let id = window.window_handle().window_id();
        cx.spawn(async move |cx| {
            if cx.update(|cx| cx.windows().iter().any(|window| window.window_id() == id)) {
                work(ns_window);
            }
        })
        .detach();
    }

    pub(super) fn restore(window: &gpui::Window, cx: &mut gpui::App) -> Result<(), String> {
        // SAFETY: the window is still open (checked by `later`), on the main thread.
        later(window, cx, |ns_window| unsafe {
            let _: () = msg_send![ns_window, deminiaturize: std::ptr::null_mut::<Object>()];
        });
        Ok(())
    }

    /// GPUI's screen points have their origin at the primary screen's top-left corner, y
    /// growing downwards; Cocoa's at its bottom-left, y growing upwards.
    pub(super) fn place(
        window: &gpui::Window,
        cx: &mut gpui::App,
        x: f32,
        y: f32,
    ) -> Result<(), String> {
        // SAFETY: as `restore`; the primary screen is the first of `screens`.
        later(window, cx, move |ns_window| unsafe {
            let screens: *mut Object = msg_send![class!(NSScreen), screens];
            let count: usize = msg_send![screens, count];
            if count == 0 {
                return;
            }
            let primary: *mut Object = msg_send![screens, objectAtIndex: 0usize];
            let frame: NSRect = msg_send![primary, frame];
            let top_left = NSPoint {
                x: f64::from(x),
                y: frame.size.height - f64::from(y),
            };
            let _: () = msg_send![ns_window, setFrameTopLeftPoint: top_left];
        });
        Ok(())
    }

    /// Answers `backingScaleFactor` with the simulated scale, else as the screen's own class.
    extern "C" fn backing_scale_factor(this: &Object, _selector: Sel) -> f64 {
        if let Some(scale) = super::simulated_scale() {
            return f64::from(scale);
        }
        // SAFETY: `this` is an NSScreen whose class is a subclass made by `scaled_class`,
        // whose superclass is the screen's own class.
        unsafe {
            let superclass = this
                .class()
                .superclass()
                .expect("a scaled screen class has its screen's class above it");
            msg_send![super(this, superclass), backingScaleFactor]
        }
    }

    /// The subclass of `class` (an NSScreen class) answering with the simulated scale.
    fn scaled_class(class: &Class) -> Option<&'static Class> {
        let name = format!("{SCALED_SCREEN}{}", class.name());
        if let Some(scaled) = Class::get(&name) {
            return Some(scaled);
        }
        let mut declaration = ClassDecl::new(&name, class)?;
        // SAFETY: the method's signature is `backingScaleFactor`'s, `-(CGFloat)`.
        unsafe {
            declaration.add_method(
                sel!(backingScaleFactor),
                backing_scale_factor as extern "C" fn(&Object, Sel) -> f64,
            );
        }
        Some(declaration.register())
    }

    /// Makes every screen AppKit knows answer through `backing_scale_factor`: GPUI reads a
    /// window's scale factor as its screen's `backingScaleFactor`. A screen keeps that
    /// class, which answers as before once nothing is simulated.
    fn scale_screens() {
        // SAFETY: on the main thread; `screens` holds NSScreen objects, whose class is
        // swapped for a subclass that adds no state.
        unsafe {
            let screens: *mut Object = msg_send![class!(NSScreen), screens];
            let count: usize = msg_send![screens, count];
            for index in 0..count {
                let screen: *mut Object = msg_send![screens, objectAtIndex: index];
                let class = (*screen).class();
                if class.name().starts_with(SCALED_SCREEN) {
                    continue;
                }
                if let Some(scaled) = scaled_class(class) {
                    object_setClass(screen, scaled);
                }
            }
        }
    }

    /// The screens answer with the new scale; each window's view then reads it as AppKit
    /// has it do when the window's backing scale changes: GPUI's view updates its layer's
    /// scale and drawable and tells the window, which lays out and draws again.
    pub(super) fn simulate_scale(cx: &mut gpui::App, _scale: Option<f32>) {
        scale_screens();
        super::each_window_later(cx, ns_view, |view| {
            // SAFETY: GPUI's view class implements it (`viewDidChangeBackingProperties`),
            // called on the main thread outside any update of the app.
            unsafe {
                let _: () = msg_send![view, viewDidChangeBackingProperties];
            }
        });
    }

    /// A new window's screen answers with the simulated scale already.
    pub(super) fn opened(_window: &gpui::Window, _cx: &mut gpui::App) {}
}

#[cfg(target_os = "windows")]
mod platform {
    use crate::gpui;
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use windows::Win32::{
        Foundation::{HWND, LPARAM, RECT, WPARAM},
        UI::{
            HiDpi::GetDpiForWindow,
            WindowsAndMessaging::{
                GetWindowRect, IsIconic, SendMessageW, SetWindowPos, ShowWindow, SWP_NOACTIVATE,
                SWP_NOSIZE, SWP_NOZORDER, SW_RESTORE, WM_DPICHANGED,
            },
        },
    };

    /// The DPI Windows calls 100 %.
    const DEFAULT_DPI: f32 = 96.0;

    fn hwnd(window: &gpui::Window) -> Option<isize> {
        match HasWindowHandle::window_handle(window).ok()?.as_raw() {
            RawWindowHandle::Win32(handle) => Some(handle.hwnd.get()),
            _ => None,
        }
    }

    fn handle(hwnd: isize) -> HWND {
        HWND(hwnd as *mut std::ffi::c_void)
    }

    pub(super) fn minimized(window: &gpui::Window) -> Option<bool> {
        let hwnd = hwnd(window)?;
        Some(unsafe { IsIconic(handle(hwnd)) }.as_bool())
    }

    pub(super) fn maximized(window: &gpui::Window) -> bool {
        window.is_maximized()
    }

    pub(super) fn fullscreen(window: &gpui::Window) -> bool {
        window.is_fullscreen()
    }

    pub(super) fn toggle_fullscreen(window: &gpui::Window) {
        window.toggle_fullscreen();
    }

    /// Done once the update calling this is over: Windows sends the messages GPUI handles
    /// (`WM_SIZE`, `WM_MOVE`) while the call runs.
    fn later(window: &gpui::Window, cx: &mut gpui::App, work: impl FnOnce(HWND) + 'static) {
        let Some(hwnd) = hwnd(window) else {
            return;
        };
        let id = window.window_handle().window_id();
        cx.spawn(async move |cx| {
            if cx.update(|cx| cx.windows().iter().any(|window| window.window_id() == id)) {
                work(handle(hwnd));
            }
        })
        .detach();
    }

    pub(super) fn restore(window: &gpui::Window, cx: &mut gpui::App) -> Result<(), String> {
        later(window, cx, |hwnd| unsafe {
            if IsIconic(hwnd).as_bool() {
                let _ = ShowWindow(hwnd, SW_RESTORE);
            }
        });
        Ok(())
    }

    /// GPUI's screen points on Windows are device pixels over the window's scale factor.
    pub(super) fn place(
        window: &gpui::Window,
        cx: &mut gpui::App,
        x: f32,
        y: f32,
    ) -> Result<(), String> {
        let scale = window.scale_factor();
        later(window, cx, move |hwnd| unsafe {
            let _ = SetWindowPos(
                hwnd,
                None,
                (x * scale).round() as i32,
                (y * scale).round() as i32,
                0,
                0,
                SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
            );
        });
        Ok(())
    }

    /// The window's handle and the scale GPUI has for it.
    fn scaled(window: &gpui::Window) -> Option<(isize, f32)> {
        Some((hwnd(window)?, window.scale_factor()))
    }

    /// Sends the window the `WM_DPICHANGED` Windows sends when the window's DPI changes,
    /// with the window grown or shrunk by the change about its top-left corner (the
    /// rectangle Windows suggests keeps the content's size in points). GPUI takes the new
    /// scale from it, resizes its renderer and tells the window.
    fn announce(hwnd: isize, scale_now: f32, scale: Option<f32>) {
        let hwnd = handle(hwnd);
        let dpi = match scale {
            Some(scale) => (scale * DEFAULT_DPI).round() as u32,
            None => unsafe { GetDpiForWindow(hwnd) },
        };
        if dpi == 0 || dpi == (scale_now * DEFAULT_DPI).round() as u32 {
            return;
        }
        let factor = dpi as f32 / DEFAULT_DPI / scale_now;
        let mut frame = RECT::default();
        if unsafe { GetWindowRect(hwnd, &mut frame) }.is_err() {
            return;
        }
        let suggested = RECT {
            left: frame.left,
            top: frame.top,
            right: frame.left + ((frame.right - frame.left) as f32 * factor).round() as i32,
            bottom: frame.top + ((frame.bottom - frame.top) as f32 * factor).round() as i32,
        };
        let both = (dpi & 0xFFFF) | ((dpi & 0xFFFF) << 16);
        unsafe {
            SendMessageW(
                hwnd,
                WM_DPICHANGED,
                Some(WPARAM(both as usize)),
                Some(LPARAM(&suggested as *const RECT as isize)),
            );
        }
    }

    pub(super) fn simulate_scale(cx: &mut gpui::App, scale: Option<f32>) {
        super::each_window_later(cx, scaled, move |(hwnd, scale_now)| {
            announce(hwnd, scale_now, scale)
        });
    }

    /// A window opens at its monitor's DPI: it is told the simulated one.
    pub(super) fn opened(window: &gpui::Window, cx: &mut gpui::App) {
        let Some((hwnd, _scale)) = scaled(window) else {
            return;
        };
        let id = window.window_handle().window_id();
        cx.spawn(async move |cx| {
            let scale_now = cx.update(|cx| {
                cx.windows()
                    .into_iter()
                    .find(|window| window.window_id() == id)
            });
            if let Some(handle) = scale_now {
                if let Ok(scale_now) = handle.update(cx, |_root, window, _cx| window.scale_factor())
                {
                    announce(hwnd, scale_now, super::simulated_scale());
                }
            }
        })
        .detach();
    }
}

/// X11 through a connection of its own (as `crate::ui_scale` does); Wayland through GPUI.
#[cfg(target_os = "linux")]
mod platform {
    use crate::gpui;
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use x11rb::{
        protocol::xproto::{self, ConnectionExt as _},
        wrapper::ConnectionExt as _,
    };

    /// ICCCM's `WM_STATE` of a minimized (iconified) window.
    const ICONIC_STATE: u32 = 3;

    fn x11_window(window: &gpui::Window) -> Option<xproto::Window> {
        match HasWindowHandle::window_handle(window).ok()?.as_raw() {
            RawWindowHandle::Xcb(handle) => Some(handle.window.get()),
            RawWindowHandle::Xlib(handle) => u32::try_from(handle.window).ok(),
            _ => None,
        }
    }

    fn is_wayland(window: &gpui::Window) -> bool {
        matches!(
            HasWindowHandle::window_handle(window).map(|handle| handle.as_raw()),
            Ok(RawWindowHandle::Wayland(_))
        )
    }

    /// Iconified (`WM_STATE`, which the window manager sets) or hidden (`_NET_WM_STATE`).
    /// Wayland doesn't tell a client its window was minimized: `None` there.
    pub(super) fn minimized(window: &gpui::Window) -> Option<bool> {
        let id = x11_window(window)?;
        let (connection, _screen) = x11rb::connect(None).ok()?;
        let atom = |name: &[u8]| {
            connection
                .intern_atom(false, name)
                .ok()?
                .reply()
                .ok()
                .map(|reply| reply.atom)
        };
        let (wm_state, net_wm_state, hidden) = (
            atom(b"WM_STATE")?,
            atom(b"_NET_WM_STATE")?,
            atom(b"_NET_WM_STATE_HIDDEN")?,
        );
        let property = |name, kind| {
            connection
                .get_property(false, id, name, kind, 0, 64)
                .ok()?
                .reply()
                .ok()?
                .value32()
                .map(Iterator::collect::<Vec<u32>>)
        };
        let iconic =
            property(wm_state, wm_state).is_some_and(|state| state.first() == Some(&ICONIC_STATE));
        let hidden = property(net_wm_state, u32::from(xproto::AtomEnum::ATOM))
            .is_some_and(|states| states.contains(&hidden));
        Some(iconic || hidden)
    }

    pub(super) fn maximized(window: &gpui::Window) -> bool {
        window.is_maximized()
    }

    pub(super) fn fullscreen(window: &gpui::Window) -> bool {
        window.is_fullscreen()
    }

    pub(super) fn toggle_fullscreen(window: &gpui::Window) {
        window.toggle_fullscreen();
    }

    /// X11: the window manager restores a window asked to be the active one; GPUI's
    /// activation asks that (`_NET_ACTIVE_WINDOW`). Wayland has no request for it: the
    /// activation GPUI requests (`xdg_activation`) restores it only where the compositor
    /// chooses to.
    pub(super) fn restore(window: &gpui::Window, _cx: &mut gpui::App) -> Result<(), String> {
        window.activate_window();
        Ok(())
    }

    /// Moves the window's content to `(x, y)` screen points (device pixels over GPUI's
    /// scale); the window manager puts its frame around it. GPUI follows the
    /// `ConfigureNotify` the server sends it.
    pub(super) fn place(
        window: &gpui::Window,
        _cx: &mut gpui::App,
        x: f32,
        y: f32,
    ) -> Result<(), String> {
        if is_wayland(window) {
            return Err(
                "move_unsupported: on Wayland the compositor places windows; an app can't move its own"
                    .to_string(),
            );
        }
        let id = x11_window(window).ok_or("move_unsupported: no X11 window to move")?;
        let scale = window.scale_factor();
        let (connection, _screen) =
            x11rb::connect(None).map_err(|error| format!("move_failed: {error}"))?;
        let configure = xproto::ConfigureWindowAux::new()
            .x((x * scale).round() as i32)
            .y((y * scale).round() as i32);
        connection
            .configure_window(id, &configure)
            .map_err(|error| format!("move_failed: {error}"))?;
        connection
            .sync()
            .map_err(|error| format!("move_failed: {error}"))
    }

    #[cfg(feature = "desktop")]
    pub(super) fn simulate_scale(cx: &mut gpui::App, scale: Option<f32>) {
        cx.spawn(async move |_cx| gpui_linux::simulate_scale_factor(scale))
            .detach();
    }

    #[cfg(not(feature = "desktop"))]
    pub(super) fn simulate_scale(_cx: &mut gpui::App, _scale: Option<f32>) {}

    /// gpui_linux opens new windows at the scale it simulates.
    pub(super) fn opened(_window: &gpui::Window, _cx: &mut gpui::App) {}
}

/// Anywhere else GPUI's own calls are all there is.
#[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
mod platform {
    use crate::gpui;

    pub(super) fn minimized(_window: &gpui::Window) -> Option<bool> {
        None
    }

    pub(super) fn maximized(window: &gpui::Window) -> bool {
        window.is_maximized()
    }

    pub(super) fn fullscreen(window: &gpui::Window) -> bool {
        window.is_fullscreen()
    }

    pub(super) fn toggle_fullscreen(window: &gpui::Window) {
        window.toggle_fullscreen();
    }

    pub(super) fn restore(window: &gpui::Window, _cx: &mut gpui::App) -> Result<(), String> {
        window.activate_window();
        Ok(())
    }

    pub(super) fn place(
        _window: &gpui::Window,
        _cx: &mut gpui::App,
        _x: f32,
        _y: f32,
    ) -> Result<(), String> {
        Err("move_unsupported: this platform has no way to move a window".to_string())
    }

    pub(super) fn simulate_scale(_cx: &mut gpui::App, _scale: Option<f32>) {}

    pub(super) fn opened(_window: &gpui::Window, _cx: &mut gpui::App) {}
}
