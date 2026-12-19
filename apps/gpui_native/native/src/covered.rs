//! Frames for a window on screen that the system stopped drawing, while something waits
//! for one.
//!
//! A window none of which can be seen gets no frames: on macOS AppKit reports one covered
//! by other windows (the terminal or editor driving the app) or on another Space occluded
//! (`NSWindow.occlusionState` without `NSWindowOcclusionStateVisible`) and GPUI stops its
//! display link (`gpui_macos`' `windowDidChangeOcclusionState:` stops it, and
//! `start_display_link` doesn't start it for an occluded window); on X11 the server reports
//! a window that isn't redirected by the Composite extension (a server without it, so
//! without the 32-bit visual GPUI asks for) fully obscured and `gpui_linux` stops its
//! refresh loop. Nothing the window's tree changes to is drawn until it is uncovered, and
//! the inspector reads a window as the frame drawing its latest tree drew it
//! (`GPUI.Inspector.Drawn`): every read of a covered window would wait for that frame and
//! fail.
//!
//! While a frame of such a window is waited for (`await_frame`, `await_frame_after`, the
//! clock's frames), [`drive`] asks for its frames here as the system asks for one when the
//! window must be displayed again (macOS: the view's `displayLayer:`; X11: what an Expose
//! draws, `gpui_linux::draw_if_obscured_x11`), at most once per frame interval, until no
//! frame of it is waited for or the wait's deadline passes. Nothing else changes: a window
//! nobody waits on stays as GPUI leaves it, a window that can be seen draws on its own, and
//! a minimized or hidden window (macOS: `isMiniaturized` or not `isVisible`; X11: unmapped)
//! is never drawn here, so a read of it still fails saying it doesn't draw. Headless
//! windows are never on screen and draw on their own (`crate::headless`).
//!
//! Windows needs nothing: its vsync thread invalidates every window on each vsync and the
//! desktop window manager gives a covered window its `WM_PAINT` (a minimized one draws
//! nothing: `gpui_windows` sets its frame callback aside until it is restored). Wayland
//! compositors pace a surface's frames themselves; nothing is asked of them here.

use crate::gpui;
use crate::window::SharedWindow;
use std::time::Instant;

#[cfg(any(target_os = "macos", all(target_os = "linux", feature = "desktop")))]
mod driven {
    use super::*;
    use std::{cell::RefCell, collections::HashMap, time::Duration};

    /// How often a covered window is drawn while a frame of it is waited for.
    const FRAME_INTERVAL: Duration = Duration::from_micros(16_667);

    thread_local! {
        /// The windows frames are asked for here, each until its deadline.
        static DRIVEN: RefCell<HashMap<gpui::WindowId, Instant>> = RefCell::default();
    }

    /// Draws `handle`'s window (whose state is `state`) while the system doesn't and a
    /// frame of it is waited for, until `until`.
    pub(crate) fn drive(
        handle: gpui::AnyWindowHandle,
        state: &SharedWindow,
        until: Instant,
        cx: &mut gpui::App,
    ) {
        if !state.awaits_frame() {
            return;
        }
        let id = handle.window_id();
        let running = DRIVEN.with_borrow_mut(|driven| match driven.get_mut(&id) {
            Some(deadline) => {
                *deadline = (*deadline).max(until);
                true
            }
            None => {
                driven.insert(id, until);
                false
            }
        });
        if running {
            return;
        }

        let state = state.clone();
        cx.spawn(async move |cx| loop {
            // The window, looked up again each time: it may have closed meanwhile.
            let Ok(stopped) = handle.update(cx, |_root, window, _cx| platform::stopped(window))
            else {
                DRIVEN.with_borrow_mut(|driven| driven.remove(&id));
                return;
            };
            if let Some(stopped) = stopped {
                platform::draw(stopped);
            }
            cx.background_executor().timer(FRAME_INTERVAL).await;

            let done = DRIVEN.with_borrow_mut(|driven| {
                let done = !state.awaits_frame()
                    || driven
                        .get(&id)
                        .is_none_or(|deadline| Instant::now() >= *deadline);
                if done {
                    driven.remove(&id);
                }
                done
            });
            if done {
                return;
            }
        })
        .detach();
    }
}

#[cfg(any(target_os = "macos", all(target_os = "linux", feature = "desktop")))]
pub(crate) use driven::drive;

/// Other platforms draw covered windows themselves (or pace them, Wayland).
#[cfg(not(any(target_os = "macos", all(target_os = "linux", feature = "desktop"))))]
pub(crate) fn drive(
    _handle: gpui::AnyWindowHandle,
    _state: &SharedWindow,
    _until: Instant,
    _cx: &mut gpui::App,
) {
}

#[cfg(target_os = "macos")]
mod platform {
    use crate::gpui;
    use objc::{
        msg_send,
        runtime::{Object, BOOL, NO},
        sel, sel_impl,
    };
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    /// `NSWindowOcclusionStateVisible`: some of the window can be seen.
    const OCCLUSION_VISIBLE: usize = 1 << 1;

    /// The window's content view when the window is on screen (visible, not minimized)
    /// but occluded, so its display link is stopped; None otherwise.
    pub(super) fn stopped(window: &gpui::Window) -> Option<*mut Object> {
        let RawWindowHandle::AppKit(handle) = HasWindowHandle::window_handle(window).ok()?.as_raw()
        else {
            return None;
        };
        let view = handle.ns_view.as_ptr() as *mut Object;
        // SAFETY: on the main thread, with the window open (`window` is borrowed), its
        // view and NSWindow are alive.
        unsafe {
            let ns_window: *mut Object = msg_send![view, window];
            if ns_window.is_null() {
                return None;
            }
            let visible: BOOL = msg_send![ns_window, isVisible];
            let minimized: BOOL = msg_send![ns_window, isMiniaturized];
            let occlusion: usize = msg_send![ns_window, occlusionState];
            (visible != NO && minimized == NO && occlusion & OCCLUSION_VISIBLE == 0).then_some(view)
        }
    }

    /// Has GPUI's view display its layer: the window's frame is drawn and presented.
    pub(super) fn draw(view: *mut Object) {
        // SAFETY: called on the main thread, outside any update of the app (the frame
        // updates it), right after `stopped` found the window open; `displayLayer:` is the
        // method GPUI's view class answers AppKit's display requests with.
        unsafe {
            let layer: *mut Object = msg_send![view, layer];
            let _: () = msg_send![view, displayLayer: layer];
        }
    }
}

#[cfg(all(target_os = "linux", feature = "desktop"))]
mod platform {
    use crate::gpui;
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    /// The window's X11 id; whether the server reports it fully obscured is
    /// `gpui_linux`'s to know (`draw`). None on Wayland.
    pub(super) fn stopped(window: &gpui::Window) -> Option<u32> {
        match HasWindowHandle::window_handle(window).ok()?.as_raw() {
            RawWindowHandle::Xcb(handle) => Some(handle.window.get()),
            _ => None,
        }
    }

    /// Draws the window when it is mapped but fully obscured.
    pub(super) fn draw(x_window: u32) {
        gpui_linux::draw_if_obscured_x11(x_window);
    }
}
