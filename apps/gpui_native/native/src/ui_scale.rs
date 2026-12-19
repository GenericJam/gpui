//! A display's UI scale, like a browser's zoom: every length a template gives (sizes, font
//! sizes, spacing, radii, borders, insets) is multiplied by it as the template's styles are
//! read, so text and the boxes around it grow together. Layout, hit testing and the
//! inspector stay in window points; only what the template asks for is bigger.

use std::cell::Cell;

/// The scale a display starts with: lengths as the template wrote them.
pub(crate) const DEFAULT: f32 = 1.0;

/// The coordinate space named in what the app is told about positions and sizes (bounds
/// and transfer events): template points, the space the app's own lengths are in. They are
/// window points divided by the display's UI scale, so window points only at a scale of 1.
#[cfg(feature = "real-gpui")]
pub(crate) const APP_COORDINATE_SPACE: &str = "template_points";

thread_local! {
    static DECODING: Cell<f32> = const { Cell::new(DEFAULT) };
}

/// Whether `scale` can be a display's UI scale: a finite number above zero.
pub(crate) fn valid(scale: f64) -> bool {
    scale.is_finite() && scale > 0.0 && scale <= f32::MAX as f64
}

/// The scale the current thread is decoding at, so a decode moved to another thread can
/// carry it along.
#[cfg(feature = "real-gpui")]
pub(crate) fn decoding_scale() -> f32 {
    DECODING.get()
}

/// Runs `decode` with the template lengths it reads scaled by `scale`.
pub(crate) fn decoding<T>(scale: f32, decode: impl FnOnce() -> T) -> T {
    struct Restore(f32);

    impl Drop for Restore {
        fn drop(&mut self) {
            DECODING.set(self.0);
        }
    }

    let _restore = Restore(DECODING.replace(scale));
    decode()
}

/// A template length, in window points at the scale being decoded.
pub(crate) fn points(value: f32) -> f32 {
    value * DECODING.get()
}

/// A rectangle on screen in one platform's units, y growing downwards.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Rect {
    pub(crate) x: f32,
    pub(crate) y: f32,
    pub(crate) width: f32,
    pub(crate) height: f32,
}

/// A window's outer frame (its content and the decorations around it) and the work area
/// of the screen it is on (less taskbars, docks and panels), in units of which `scale`
/// make a window point.
struct Screen {
    frame: Rect,
    work: Rect,
    scale: f32,
}

/// After the display's scale changed: makes `width` × `height` window points the
/// window's minimum size and grows the window to it if it is smaller. Both are kept to
/// what fits in the work area of the window's screen with its decorations, and a window
/// that grows moves, if it has to, so that all of it stays in the work area.
///
/// The minimum the system enforces while the user resizes the window follows on macOS,
/// Windows and X11; on Wayland it stays the one the window opened with. Wayland
/// compositors place windows themselves, so there the window only grows.
pub(crate) fn fit_minimum_size(
    window: &mut crate::gpui::Window,
    cx: &mut crate::gpui::App,
    width: f32,
    height: f32,
) {
    let viewport = window.viewport_size();
    let screen = native::screen(window).or_else(|| display_screen(window, cx));
    let Some(Screen { frame, work, scale }) = screen else {
        return;
    };
    let content = (
        f32::from(viewport.width) * scale,
        f32::from(viewport.height) * scale,
    );
    let (min_width, min_height) =
        fitting_minimum(frame, content, (width * scale, height * scale), work);
    native::set_minimum_size(window, min_width / scale, min_height / scale);
    if let Some((frame, (content_width, content_height))) =
        grown(frame, content, (min_width, min_height), work)
    {
        native::place(
            window,
            cx,
            frame,
            (content_width / scale, content_height / scale),
        );
    }
}

/// The screen as GPUI's display reports it, for platforms without a native one: the
/// display's visible bounds and the window's content, without its decorations.
fn display_screen(window: &crate::gpui::Window, cx: &crate::gpui::App) -> Option<Screen> {
    let work = window.display(cx)?.visible_bounds();
    let viewport = window.viewport_size();
    let work = Rect {
        x: f32::from(work.origin.x),
        y: f32::from(work.origin.y),
        width: f32::from(work.size.width),
        height: f32::from(work.size.height),
    };
    Some(Screen {
        frame: Rect {
            width: f32::from(viewport.width),
            height: f32::from(viewport.height),
            ..work
        },
        work,
        scale: 1.0,
    })
}

/// `minimum` content, kept to what fits in `work` with the decorations `frame` has
/// around `content`.
fn fitting_minimum(
    frame: Rect,
    content: (f32, f32),
    minimum: (f32, f32),
    work: Rect,
) -> (f32, f32) {
    let room_width = (work.width - (frame.width - content.0).max(0.0)).max(1.0);
    let room_height = (work.height - (frame.height - content.1).max(0.0)).max(1.0);
    (minimum.0.min(room_width), minimum.1.min(room_height))
}

/// Where a window with outer frame `frame` around `content` goes when its content must be
/// at least `minimum` (already `fitting_minimum`): the new frame and content, or `None`
/// when the content is large enough. The frame keeps its top-left corner unless part of
/// it would leave `work`; then it moves the least that brings it back.
fn grown(
    frame: Rect,
    content: (f32, f32),
    minimum: (f32, f32),
    work: Rect,
) -> Option<(Rect, (f32, f32))> {
    let target = (content.0.max(minimum.0), content.1.max(minimum.1));
    if target == content {
        return None;
    }
    let width = frame.width + target.0 - content.0;
    let height = frame.height + target.1 - content.1;
    let x = frame.x.min(work.x + work.width - width).max(work.x);
    let y = frame.y.min(work.y + work.height - height).max(work.y);
    Some((
        Rect {
            x,
            y,
            width,
            height,
        },
        target,
    ))
}

/// The work area of the screen windows open on, in window points: the primary display's
/// visible bounds; on X11 the window manager's `_NET_WORKAREA`, which GPUI doesn't read.
pub(crate) fn work_area(cx: &crate::gpui::App) -> Option<crate::gpui::Bounds<crate::gpui::Pixels>> {
    let display = cx.primary_display()?;
    #[cfg(target_os = "linux")]
    if let Some(work) = native::x11_work_area(f32::from(display.bounds().size.width)) {
        return Some(work);
    }
    Some(display.visible_bounds())
}

/// Whether `id` is still one of the app's windows: work deferred past a window update
/// (see `native::place`) checks before reaching for its native window.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn is_open(cx: &crate::gpui::AsyncApp, id: crate::gpui::WindowId) -> bool {
    cx.update(|cx| cx.windows().iter().any(|window| window.window_id() == id))
}

/// macOS: the `NSWindow`'s frame and its screen's `visibleFrame`, in points. Cocoa's y
/// grows upwards: negating it (in one global space for both) makes it grow downwards.
#[cfg(target_os = "macos")]
mod native {
    use super::{Rect, Screen};
    use objc::{
        class, msg_send,
        runtime::{Object, YES},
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

    fn ns_window(window: &crate::gpui::Window) -> Option<*mut Object> {
        let Ok(RawWindowHandle::AppKit(handle)) =
            HasWindowHandle::window_handle(window).map(|handle| handle.as_raw())
        else {
            return None;
        };
        let view = handle.ns_view.as_ptr() as *mut Object;
        let ns_window: *mut Object = unsafe { msg_send![view, window] };
        (!ns_window.is_null()).then_some(ns_window)
    }

    fn rect(rect: NSRect) -> Rect {
        Rect {
            x: rect.origin.x as f32,
            y: -(rect.origin.y + rect.size.height) as f32,
            width: rect.size.width as f32,
            height: rect.size.height as f32,
        }
    }

    pub(super) fn screen(window: &crate::gpui::Window) -> Option<Screen> {
        let ns_window = ns_window(window)?;
        unsafe {
            let frame: NSRect = msg_send![ns_window, frame];
            let mut screen: *mut Object = msg_send![ns_window, screen];
            if screen.is_null() {
                screen = msg_send![class!(NSScreen), mainScreen];
            }
            if screen.is_null() {
                return None;
            }
            let work: NSRect = msg_send![screen, visibleFrame];
            Some(Screen {
                frame: rect(frame),
                work: rect(work),
                scale: 1.0,
            })
        }
    }

    pub(super) fn set_minimum_size(window: &crate::gpui::Window, width: f32, height: f32) {
        if let Some(ns_window) = ns_window(window) {
            let minimum = NSSize {
                width: f64::from(width),
                height: f64::from(height),
            };
            let _: () = unsafe { msg_send![ns_window, setContentMinSize: minimum] };
        }
    }

    /// Sets the frame once the window update calling this is over, as GPUI's own resize
    /// does: the window's resize notification updates it.
    pub(super) fn place(
        window: &crate::gpui::Window,
        cx: &mut crate::gpui::App,
        frame: Rect,
        _content: (f32, f32),
    ) {
        let Some(ns_window) = ns_window(window) else {
            return;
        };
        let id = window.window_handle().window_id();
        let frame = NSRect {
            origin: NSPoint {
                x: f64::from(frame.x),
                y: -f64::from(frame.y + frame.height),
            },
            size: NSSize {
                width: f64::from(frame.width),
                height: f64::from(frame.height),
            },
        };
        cx.spawn(async move |cx| {
            if super::is_open(cx, id) {
                let _: () = unsafe { msg_send![ns_window, setFrame: frame display: YES] };
            }
        })
        .detach();
    }
}

/// Windows: the window rectangle and its monitor's work area, in device pixels.
#[cfg(target_os = "windows")]
mod native {
    use super::{Rect, Screen};
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use std::sync::Mutex;
    use windows::Win32::{
        Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM},
        Graphics::Gdi::{
            GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST,
        },
        UI::WindowsAndMessaging::{
            CallWindowProcW, DefWindowProcW, GetClientRect, GetWindowRect, SetWindowLongPtrW,
            SetWindowPos, GWLP_WNDPROC, MINMAXINFO, SWP_NOACTIVATE, SWP_NOZORDER, WM_GETMINMAXINFO,
            WM_NCDESTROY, WNDPROC,
        },
    };

    fn hwnd(window: &crate::gpui::Window) -> Option<HWND> {
        match HasWindowHandle::window_handle(window).map(|handle| handle.as_raw()) {
            Ok(RawWindowHandle::Win32(handle)) => Some(HWND(handle.hwnd.get() as *mut _)),
            _ => None,
        }
    }

    fn rect(rect: RECT) -> Rect {
        Rect {
            x: rect.left as f32,
            y: rect.top as f32,
            width: (rect.right - rect.left) as f32,
            height: (rect.bottom - rect.top) as f32,
        }
    }

    pub(super) fn screen(window: &crate::gpui::Window) -> Option<Screen> {
        let hwnd = hwnd(window)?;
        unsafe {
            let mut frame = RECT::default();
            GetWindowRect(hwnd, &mut frame).ok()?;
            let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
            let mut info = MONITORINFO {
                cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if !GetMonitorInfoW(monitor, &mut info).as_bool() {
                return None;
            }
            Some(Screen {
                frame: rect(frame),
                work: rect(info.rcWork),
                scale: window.scale_factor(),
            })
        }
    }

    /// A window whose procedure answers `WM_GETMINMAXINFO` with `minimum` (client size in
    /// device pixels) before handing every message to its `previous` procedure, GPUI's,
    /// which keeps the minimum the window opened with.
    #[derive(Clone, Copy)]
    struct Subclassed {
        hwnd: isize,
        previous: isize,
        minimum: (i32, i32),
    }

    static SUBCLASSED: Mutex<Vec<Subclassed>> = Mutex::new(Vec::new());

    fn subclassed() -> std::sync::MutexGuard<'static, Vec<Subclassed>> {
        SUBCLASSED.lock().unwrap_or_else(|error| error.into_inner())
    }

    /// Answers `WM_GETMINMAXINFO` with the window's minimum (subclassing its window
    /// procedure the first time), plus its frame, as GPUI does.
    pub(super) fn set_minimum_size(window: &crate::gpui::Window, width: f32, height: f32) {
        let Some(hwnd) = hwnd(window) else {
            return;
        };
        let scale = window.scale_factor();
        let minimum = (
            (width * scale).ceil() as i32,
            (height * scale).ceil() as i32,
        );
        let mut windows = subclassed();
        match windows
            .iter_mut()
            .find(|window| window.hwnd == hwnd.0 as isize)
        {
            Some(window) => window.minimum = minimum,
            None => {
                let previous = unsafe {
                    SetWindowLongPtrW(hwnd, GWLP_WNDPROC, minimum_procedure as *const () as isize)
                };
                windows.push(Subclassed {
                    hwnd: hwnd.0 as isize,
                    previous,
                    minimum,
                });
            }
        }
    }

    unsafe extern "system" fn minimum_procedure(
        hwnd: HWND,
        message: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        let entry = subclassed()
            .iter()
            .find(|window| window.hwnd == hwnd.0 as isize)
            .copied();
        let Some(Subclassed {
            previous,
            minimum: (width, height),
            ..
        }) = entry
        else {
            return unsafe { DefWindowProcW(hwnd, message, wparam, lparam) };
        };
        let previous: WNDPROC = unsafe { std::mem::transmute(previous) };
        if message == WM_NCDESTROY {
            subclassed().retain(|window| window.hwnd != hwnd.0 as isize);
        }
        let result = unsafe { CallWindowProcW(previous, hwnd, message, wparam, lparam) };
        if message == WM_GETMINMAXINFO {
            let (mut frame, mut client) = (RECT::default(), RECT::default());
            if unsafe {
                GetWindowRect(hwnd, &mut frame).is_ok() && GetClientRect(hwnd, &mut client).is_ok()
            } {
                let info = unsafe { &mut *(lparam.0 as *mut MINMAXINFO) };
                info.ptMinTrackSize.x =
                    width + (frame.right - frame.left) - (client.right - client.left);
                info.ptMinTrackSize.y =
                    height + (frame.bottom - frame.top) - (client.bottom - client.top);
                return LRESULT(0);
            }
        }
        result
    }

    /// Moves and resizes the window once the window update calling this is over, as
    /// GPUI's own resize does: its `WM_SIZE` handling updates the window.
    pub(super) fn place(
        window: &crate::gpui::Window,
        cx: &mut crate::gpui::App,
        frame: Rect,
        _content: (f32, f32),
    ) {
        let Some(hwnd) = hwnd(window) else {
            return;
        };
        let id = window.window_handle().window_id();
        let hwnd = hwnd.0 as isize;
        cx.spawn(async move |cx| {
            if super::is_open(cx, id) {
                let _ = unsafe {
                    SetWindowPos(
                        HWND(hwnd as *mut _),
                        None,
                        frame.x.round() as i32,
                        frame.y.round() as i32,
                        frame.width.round() as i32,
                        frame.height.round() as i32,
                        SWP_NOZORDER | SWP_NOACTIVATE,
                    )
                };
            }
        })
        .detach();
    }
}

/// X11: the window's place on the root window with the window manager's frame around it
/// (`_NET_FRAME_EXTENTS`) and the work area (`_NET_WORKAREA`, else the whole screen), in
/// device pixels, through a connection of its own. Elsewhere on Linux (Wayland, no
/// display) there is no native screen: GPUI's display stands in.
#[cfg(target_os = "linux")]
mod native {
    use super::{Rect, Screen};
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use x11rb::{
        connection::Connection,
        properties::WmSizeHints,
        protocol::xproto::{self, ConnectionExt as _},
        rust_connection::RustConnection,
        wrapper::ConnectionExt as _,
    };

    fn x11_window(window: &crate::gpui::Window) -> Option<xproto::Window> {
        match HasWindowHandle::window_handle(window).map(|handle| handle.as_raw()) {
            Ok(RawWindowHandle::Xcb(handle)) => Some(handle.window.get()),
            Ok(RawWindowHandle::Xlib(handle)) => u32::try_from(handle.window).ok(),
            _ => None,
        }
    }

    fn cardinals(
        connection: &RustConnection,
        window: xproto::Window,
        name: &[u8],
        length: u32,
    ) -> Option<Vec<u32>> {
        let atom = connection.intern_atom(true, name).ok()?.reply().ok()?.atom;
        if atom == x11rb::NONE {
            return None;
        }
        let reply = connection
            .get_property(false, window, atom, xproto::AtomEnum::CARDINAL, 0, length)
            .ok()?
            .reply()
            .ok()?;
        reply.value32().map(Iterator::collect)
    }

    /// The current desktop's `_NET_WORKAREA`, else the whole root window.
    fn work(connection: &RustConnection, root: &xproto::Screen) -> Rect {
        let desktop = cardinals(connection, root.root, b"_NET_CURRENT_DESKTOP", 1)
            .and_then(|desktop| desktop.first().copied())
            .unwrap_or(0) as usize;
        let areas = cardinals(connection, root.root, b"_NET_WORKAREA", 4 * 64).unwrap_or_default();
        match areas.get(4 * desktop..4 * desktop + 4) {
            Some(&[x, y, width, height]) if width > 0 && height > 0 => Rect {
                x: x as f32,
                y: y as f32,
                width: width as f32,
                height: height as f32,
            },
            _ => Rect {
                x: 0.0,
                y: 0.0,
                width: f32::from(root.width_in_pixels),
                height: f32::from(root.height_in_pixels),
            },
        }
    }

    /// The X server's work area in window points, when GPUI runs on X11: `display_width`
    /// (the primary display's width in points) over the root window's in pixels is GPUI's
    /// scale.
    pub(super) fn x11_work_area(
        display_width: f32,
    ) -> Option<crate::gpui::Bounds<crate::gpui::Pixels>> {
        use crate::gpui::{point, px, size, Bounds};

        if crate::gpui::guess_compositor() != "X11" || display_width <= 0.0 {
            return None;
        }
        let (connection, screen) = x11rb::connect(None).ok()?;
        let root = connection.setup().roots.get(screen)?;
        let scale = f32::from(root.width_in_pixels) / display_width;
        let work = work(&connection, root);
        Some(Bounds {
            origin: point(px(work.x / scale), px(work.y / scale)),
            size: size(px(work.width / scale), px(work.height / scale)),
        })
    }

    pub(super) fn screen(window: &crate::gpui::Window) -> Option<Screen> {
        let id = x11_window(window)?;
        let (connection, screen) = x11rb::connect(None).ok()?;
        let root = connection.setup().roots.get(screen)?;
        let geometry = connection.get_geometry(id).ok()?.reply().ok()?;
        let at = connection
            .translate_coordinates(id, root.root, 0, 0)
            .ok()?
            .reply()
            .ok()?;
        let extents = cardinals(&connection, id, b"_NET_FRAME_EXTENTS", 4)
            .filter(|extents| extents.len() == 4)
            .unwrap_or(vec![0; 4]);
        let [left, right, top, bottom] = [0, 1, 2, 3].map(|index| extents[index] as f32);
        Some(Screen {
            frame: Rect {
                x: f32::from(at.dst_x) - left,
                y: f32::from(at.dst_y) - top,
                width: f32::from(geometry.width) + left + right,
                height: f32::from(geometry.height) + top + bottom,
            },
            work: work(&connection, root),
            scale: window.scale_factor(),
        })
    }

    /// Updates the minimum in the window's `WM_NORMAL_HINTS`, keeping the rest GPUI set.
    pub(super) fn set_minimum_size(window: &crate::gpui::Window, width: f32, height: f32) {
        let Some(id) = x11_window(window) else {
            return;
        };
        let scale = window.scale_factor();
        let Ok((connection, _screen)) = x11rb::connect(None) else {
            return;
        };
        let mut hints = WmSizeHints::get_normal_hints(&connection, id)
            .ok()
            .and_then(|cookie| cookie.reply().ok())
            .flatten()
            .unwrap_or_default();
        hints.min_size = Some((
            (width * scale).ceil() as i32,
            (height * scale).ceil() as i32,
        ));
        if hints.set_normal_hints(&connection, id).is_ok() {
            let _ = connection.sync();
        }
    }

    /// Moves and resizes the window: its frame's top-left corner to `frame`'s (the window
    /// manager places the frame there, the window's gravity being north-west) and its
    /// content to `content`. GPUI follows the `ConfigureNotify` the server sends it.
    pub(super) fn place(
        window: &mut crate::gpui::Window,
        _cx: &mut crate::gpui::App,
        frame: Rect,
        content: (f32, f32),
    ) {
        let Some(id) = x11_window(window) else {
            window.resize(crate::gpui::size(
                crate::gpui::px(content.0),
                crate::gpui::px(content.1),
            ));
            return;
        };
        let scale = window.scale_factor();
        let Ok((connection, _screen)) = x11rb::connect(None) else {
            return;
        };
        let configure = xproto::ConfigureWindowAux::new()
            .x(frame.x.round() as i32)
            .y(frame.y.round() as i32)
            .width((content.0 * scale).round() as u32)
            .height((content.1 * scale).round() as u32);
        if connection.configure_window(id, &configure).is_ok() {
            let _ = connection.sync();
        }
    }
}

/// Anywhere else: GPUI's display and resize.
#[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
mod native {
    use super::{Rect, Screen};

    pub(super) fn screen(_window: &crate::gpui::Window) -> Option<Screen> {
        None
    }

    pub(super) fn set_minimum_size(_window: &crate::gpui::Window, _width: f32, _height: f32) {}

    pub(super) fn place(
        window: &mut crate::gpui::Window,
        _cx: &mut crate::gpui::App,
        _frame: Rect,
        content: (f32, f32),
    ) {
        window.resize(crate::gpui::size(
            crate::gpui::px(content.0),
            crate::gpui::px(content.1),
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::{decoding, fitting_minimum, grown, points, valid, Rect};

    #[test]
    fn lengths_are_template_points_outside_a_decode() {
        assert_eq!(points(12.0), 12.0);
    }

    #[test]
    fn a_decode_reads_lengths_at_its_scale_and_restores_the_previous_one() {
        assert_eq!(decoding(1.5, || points(12.0)), 18.0);
        assert_eq!(
            decoding(2.0, || (points(10.0), decoding(1.25, || points(8.0)))),
            (20.0, 10.0)
        );
        assert_eq!(points(12.0), 12.0);
    }

    #[test]
    fn the_scale_is_restored_when_a_decode_panics() {
        let _ = std::panic::catch_unwind(|| decoding(3.0, || panic!("bad term")));
        assert_eq!(points(4.0), 4.0);
    }

    fn rect(x: f32, y: f32, width: f32, height: f32) -> Rect {
        Rect {
            x,
            y,
            width,
            height,
        }
    }

    #[test]
    fn a_minimum_is_kept_to_the_work_area_less_the_decorations() {
        // A 30-point title bar over 1000 x 700 of content, on a 1600 x 1000 work area.
        let frame = rect(100.0, 50.0, 1000.0, 730.0);
        let work = rect(0.0, 0.0, 1600.0, 1000.0);
        assert_eq!(
            fitting_minimum(frame, (1000.0, 700.0), (900.0, 600.0), work),
            (900.0, 600.0)
        );
        assert_eq!(
            fitting_minimum(frame, (1000.0, 700.0), (1575.0, 1050.0), work),
            (1575.0, 970.0)
        );
        assert_eq!(
            fitting_minimum(frame, (1000.0, 700.0), (2000.0, 1200.0), work),
            (1600.0, 970.0)
        );
    }

    #[test]
    fn a_window_grows_to_its_minimum_and_moves_back_into_the_work_area() {
        let work = rect(0.0, 30.0, 1600.0, 970.0);
        // Large enough already: it stays as it is.
        let frame = rect(160.0, 100.0, 1280.0, 830.0);
        assert_eq!(grown(frame, (1280.0, 800.0), (900.0, 600.0), work), None);

        // 1.75 times 900 x 600, kept to the work area (970 high less the 30-point title
        // bar): its top-left corner moves just enough to keep all of it on screen.
        let minimum = fitting_minimum(frame, (1280.0, 800.0), (1575.0, 1050.0), work);
        assert_eq!(
            grown(frame, (1280.0, 800.0), minimum, work),
            Some((rect(25.0, 30.0, 1575.0, 970.0), (1575.0, 940.0)))
        );

        // Room to grow where it is: it keeps its place.
        let small = rect(10.0, 40.0, 400.0, 330.0);
        assert_eq!(
            grown(small, (400.0, 300.0), (500.0, 400.0), work),
            Some((rect(10.0, 40.0, 500.0, 430.0), (500.0, 400.0)))
        );
    }

    #[test]
    fn only_finite_positive_scales_are_valid() {
        assert!(valid(1.0) && valid(2.25) && valid(0.5));
        assert!(!valid(0.0) && !valid(-1.0) && !valid(f64::NAN) && !valid(f64::INFINITY));
    }
}
