//! A display's UI scale, like a browser's zoom: every length a template gives (sizes, font
//! sizes, spacing, radii, borders, insets) is multiplied by it as the template's styles are
//! read, so text and the boxes around it grow together. Layout, hit testing and the
//! inspector stay in window points; only what the template asks for is bigger.

use crate::window::{Allowance, TitleBarPlacement};
use std::{cell::Cell, rc::Rc};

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

/// A window's outer frame and the content inside it, where GPUI puts it.
type Placement = (Rect, (f32, f32));

/// A window the UI scale made larger: its frame and content before that and the frame and
/// content GPUI gave it, in the units of the `Screen` they were read from, `scale` of
/// which made a window point then.
#[derive(Clone, Copy, Debug, PartialEq)]
struct ScaleGrowth {
    before: Placement,
    placed: Placement,
    scale: f32,
}

impl ScaleGrowth {
    /// The growth while the window, `now` in units `scale` of which make a window point,
    /// is as it left it: where GPUI put it, or changed for a new display scale alone
    /// (Windows resizes a window by its new DPI): the same top-left corner and the same
    /// content in window points. The frame from before is then taken to the new scale with
    /// the window, its decorations as they are now. A window the user resized or moved
    /// since, also to a screen of another scale, has none.
    fn holding(self, now: Placement, scale: f32) -> Option<Self> {
        let (frame, content) = now;
        if same_place(self.placed.0, frame) {
            return Some(Self { scale, ..self });
        }
        let ratio = scale / self.scale;
        let ((before, before_content), (placed, placed_content)) = (self.before, self.placed);
        let scaled = |(width, height): (f32, f32)| (width * ratio, height * ratio);
        if (ratio - 1.0).abs() < 1.0e-3
            || !same_size((placed.x, placed.y), (frame.x, frame.y))
            || !same_size(scaled(placed_content), content)
        {
            return None;
        }
        let before_content = scaled(before_content);
        Some(Self {
            before: (
                Rect {
                    x: frame.x + (before.x - placed.x) * ratio,
                    y: frame.y + (before.y - placed.y) * ratio,
                    width: before_content.0 + frame.width - content.0,
                    height: before_content.1 + frame.height - content.1,
                },
                before_content,
            ),
            placed: now,
            scale,
        })
    }
}

/// A window's placement GPUI asked for, by number, until the platform makes it.
type PendingPlacement = Rc<Cell<Option<(u64, Placement)>>>;

/// What the UI scale did to one window: how it last grew it, and the placement GPUI asked
/// for that the platform hasn't made yet (macOS and Windows make it after the window
/// update asking for it).
#[derive(Debug, Default)]
pub(crate) struct Scaling {
    growth: Option<ScaleGrowth>,
    pending: PendingPlacement,
    placements: u64,
}

/// One placement of a window, made only while no later one has replaced it.
pub(crate) struct Ticket {
    pending: PendingPlacement,
    number: u64,
}

impl Ticket {
    /// Whether this is still the placement to make; from then on it counts as made.
    pub(crate) fn take(&self) -> bool {
        let current = matches!(self.pending.get(), Some((number, _)) if number == self.number);
        if current {
            self.pending.set(None);
        }
        current
    }
}

impl Scaling {
    /// At a new scale: where the window, `now` in units `scale` of which make a window
    /// point, goes to `fit` (see `rescaled`), and the ticket to place it with. A placement
    /// still to be made counts as made: the window is where GPUI is putting it.
    fn rescale(&mut self, now: Placement, scale: f32, fit: Fit) -> Option<(Placement, Ticket)> {
        let now = self
            .pending
            .get()
            .map_or(now, |(_number, placement)| placement);
        let growth = self.growth.and_then(|growth| growth.holding(now, scale));
        let (place, growth) = rescaled(now, fit, growth, scale);
        self.growth = growth;
        let place = place?;
        self.placements += 1;
        self.pending.set(Some((self.placements, place)));
        Some((
            place,
            Ticket {
                pending: self.pending.clone(),
                number: self.placements,
            },
        ))
    }
}

/// What a window must fit at a scale, in the units of its screen: its `minimum` content
/// (already within what the work area has room for), the `work` area and the `margin`
/// kept from its edges.
#[derive(Clone, Copy, Debug)]
struct Fit {
    minimum: (f32, f32),
    work: Rect,
    margin: f32,
}

/// After the display's scale changed: makes `width` × `height` window points the
/// window's minimum size and grows the window to it if it is smaller. Both are kept to
/// what fits in the work area of the window's screen with its decorations, leaving it
/// `allowance` as a window opening there does, and a window that grows moves, if it has
/// to, so that all of it stays in the work area. `scaling` is the window's: a window the
/// scale grew and the user left alone since goes back to its size and place from before
/// the growth (cut to the work area if it no longer fits) once the scale no longer needs
/// it larger.
///
/// The minimum the system enforces while the user resizes the window follows on macOS,
/// Windows and X11; on Wayland it stays the one the window opened with. Wayland
/// compositors place windows themselves, so there the window only changes size.
pub(crate) fn fit_minimum_size(
    window: &mut crate::gpui::Window,
    cx: &mut crate::gpui::App,
    width: f32,
    height: f32,
    allowance: Allowance,
    scaling: &mut Scaling,
) {
    let viewport = window.viewport_size();
    let screen = native::screen(window).or_else(|| display_screen(window, cx));
    let Some(Screen { frame, work, scale }) = screen else {
        return;
    };
    let allowance = allowance.scaled(scale);
    let content = (
        f32::from(viewport.width) * scale,
        f32::from(viewport.height) * scale,
    );
    let minimum = fitting_minimum(
        frame,
        content,
        (width * scale, height * scale),
        work,
        allowance,
    );
    native::set_minimum_size(window, minimum.0 / scale, minimum.1 / scale);
    let fit = Fit {
        minimum,
        work,
        margin: allowance.margin,
    };
    if let Some(((frame, (content_width, content_height)), ticket)) =
        scaling.rescale((frame, content), scale, fit)
    {
        native::place(
            window,
            cx,
            frame,
            (content_width / scale, content_height / scale),
            ticket,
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

/// The most content a window with outer frame `frame` around `content` has room for in
/// `work` less `allowance`: a margin at every edge, and above the content the decorations
/// `frame` has around it or, when they are smaller (a window manager yet to decorate the
/// window, or none), the title bar the allowance leaves room for. A window never grows
/// larger than it would open.
fn room(frame: Rect, content: (f32, f32), work: Rect, allowance: Allowance) -> (f32, f32) {
    let decorations = (
        (frame.width - content.0).max(0.0),
        (frame.height - content.1).max(allowance.title_bar),
    );
    (
        (work.width - 2.0 * allowance.margin - decorations.0).max(1.0),
        (work.height - 2.0 * allowance.margin - decorations.1).max(1.0),
    )
}

/// `minimum` content, kept to the `room` in `work` (less `allowance`) of a window with
/// outer frame `frame` around `content`.
fn fitting_minimum(
    frame: Rect,
    content: (f32, f32),
    minimum: (f32, f32),
    work: Rect,
    allowance: Allowance,
) -> (f32, f32) {
    let (room_width, room_height) = room(frame, content, work, allowance);
    (minimum.0.min(room_width), minimum.1.min(room_height))
}

/// Where a window with outer frame `frame` around `content` goes when its content must be
/// at least `minimum` (already `fitting_minimum`): the new frame and content, or `None`
/// when the content is large enough. The frame keeps its top-left corner unless part of
/// it would leave `work`; then it moves the least that brings it back `margin` in from
/// the work area's edges (as far as there is room).
fn grown(
    frame: Rect,
    content: (f32, f32),
    minimum: (f32, f32),
    work: Rect,
    margin: f32,
) -> Option<Placement> {
    let target = (content.0.max(minimum.0), content.1.max(minimum.1));
    if target == content {
        return None;
    }
    let width = frame.width + target.0 - content.0;
    let height = frame.height + target.1 - content.1;
    Some((
        Rect {
            x: kept_in(frame.x, width, work.x, work.width, margin),
            y: kept_in(frame.y, height, work.y, work.height, margin),
            width,
            height,
        },
        target,
    ))
}

/// Where `length` starting at `start` goes along one axis of a work area `extent` long
/// from `origin`: where it is if it fits there, else `margin` in from the edge it crossed.
fn kept_in(start: f32, length: f32, origin: f32, extent: f32, margin: f32) -> f32 {
    if start >= origin && start + length <= origin + extent {
        return start;
    }
    let margin = margin.min(((extent - length) / 2.0).max(0.0));
    start
        .min(origin + extent - margin - length)
        .max(origin + margin)
}

/// `placement` fitted to `work`: as it is when its frame fits there, else with its
/// content cut to what the work area holds with the frame's decorations.
fn within((frame, content): Placement, work: Rect) -> Placement {
    if frame.width <= work.width && frame.height <= work.height {
        return (frame, content);
    }
    let fitted = (
        content
            .0
            .min((work.width - (frame.width - content.0)).max(1.0)),
        content
            .1
            .min((work.height - (frame.height - content.1)).max(1.0)),
    );
    (
        Rect {
            width: frame.width - content.0 + fitted.0,
            height: frame.height - content.1 + fitted.1,
            ..frame
        },
        fitted,
    )
}

/// Where a window, `now` (its frame and content) in units `scale` of which make a window
/// point, goes at a new scale to `fit`, given the `growth` an earlier scale gave it that
/// still holds (`ScaleGrowth::holding`): the placement when it changes, and the growth to
/// remember. A window an earlier scale grew starts again from before that: back to its
/// size (cut to the work area if it no longer fits there) and place, kept in the work
/// area, or grown from there to the minimum. Any other window (never grown, or resized
/// or moved by the user since) grows from where it is, or stays as it is.
fn rescaled(
    now: Placement,
    fit: Fit,
    growth: Option<ScaleGrowth>,
    scale: f32,
) -> (Option<Placement>, Option<ScaleGrowth>) {
    let Fit {
        minimum,
        work,
        margin,
    } = fit;
    let before = growth.map_or(now, |growth| growth.before);
    let (from, from_content) = match growth {
        Some(_) => within(before, work),
        None => now,
    };
    let (target, target_content) = match grown(from, from_content, minimum, work, margin) {
        Some(grown) => grown,
        None if growth.is_some() => {
            let back = Rect {
                x: kept_in(from.x, from.width, work.x, work.width, margin),
                y: kept_in(from.y, from.height, work.y, work.height, margin),
                ..from
            };
            (back, from_content)
        }
        None => return (None, None),
    };
    let growth = (target_content != from_content).then_some(ScaleGrowth {
        before,
        placed: (target, target_content),
        scale,
    });
    let place = (!same_place(target, now.0)).then_some((target, target_content));
    (place, growth)
}

/// Whether two frames are the same to within the rounding of the platform's units.
fn same_place(a: Rect, b: Rect) -> bool {
    same_size((a.x, a.y), (b.x, b.y)) && same_size((a.width, a.height), (b.width, b.height))
}

/// Whether two sizes are the same to within the rounding of the platform's units (twice
/// that for a size taken from one scale to another).
fn same_size(a: (f32, f32), b: (f32, f32)) -> bool {
    (a.0 - b.0).abs() <= 2.0 && (a.1 - b.1).abs() <= 2.0
}

/// Where windows open: the work area of the screen they open on, in window points (the
/// primary display's visible bounds; on X11 the window manager's `_NET_WORKAREA`, which
/// GPUI doesn't read), as `[x, y, width, height]`, and where a system title bar of
/// `title_bar` points goes around the origin a window opens at there.
pub(crate) fn opening_area(
    cx: &crate::gpui::App,
    title_bar: f32,
) -> Option<([f32; 4], TitleBarPlacement)> {
    let display = cx.primary_display()?;
    let area = |work: crate::gpui::Bounds<crate::gpui::Pixels>| {
        [
            f32::from(work.origin.x),
            f32::from(work.origin.y),
            f32::from(work.size.width),
            f32::from(work.size.height),
        ]
    };
    #[cfg(target_os = "linux")]
    if let Some((work, title_bar)) =
        native::x11_opening_area(f32::from(display.bounds().size.width), title_bar)
    {
        return Some((area(work), title_bar));
    }
    Some((area(display.visible_bounds()), native::title_bar(title_bar)))
}

/// Where the window's content is on screen now, in window points, where GPUI's own bounds
/// can be behind: on X11 GPUI keeps the place a window opened at when the window moves
/// as it is resized (growing to a new minimum does both). `None` elsewhere: GPUI's bounds
/// follow the window there.
pub(crate) fn content_origin(window: &crate::gpui::Window) -> Option<(f32, f32)> {
    native::content_origin(window)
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
    use super::{Rect, Screen, TitleBarPlacement};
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

    /// GPUI puts the frame's top-left corner where the window opens
    /// (`setFrameTopLeftPoint`): the title bar is below the origin.
    pub(super) fn title_bar(height: f32) -> TitleBarPlacement {
        TitleBarPlacement {
            height,
            above_origin: 0.0,
        }
    }

    /// GPUI reads the window's place from its `NSWindow` each time.
    pub(super) fn content_origin(_window: &crate::gpui::Window) -> Option<(f32, f32)> {
        None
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
    /// does (the window's resize notification updates it), unless a later placement of
    /// the window replaced this one by then.
    pub(super) fn place(
        window: &crate::gpui::Window,
        cx: &mut crate::gpui::App,
        frame: Rect,
        _content: (f32, f32),
        ticket: super::Ticket,
    ) {
        let Some(ns_window) = ns_window(window) else {
            ticket.take();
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
            if ticket.take() && super::is_open(cx, id) {
                let _: () = unsafe { msg_send![ns_window, setFrame: frame display: YES] };
            }
        })
        .detach();
    }
}

/// Windows: the window rectangle and its monitor's work area, in device pixels.
#[cfg(target_os = "windows")]
mod native {
    use super::{Rect, Screen, TitleBarPlacement};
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

    /// GPUI spreads the frame (title bar and borders) evenly around the bounds a window
    /// opens with (`calculate_window_rect`): half of it goes above the origin.
    pub(super) fn title_bar(height: f32) -> TitleBarPlacement {
        TitleBarPlacement {
            height,
            above_origin: height / 2.0,
        }
    }

    /// GPUI follows the window's place from its `WM_MOVE` messages.
    pub(super) fn content_origin(_window: &crate::gpui::Window) -> Option<(f32, f32)> {
        None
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
    /// GPUI's own resize does (its `WM_SIZE` handling updates the window), unless a later
    /// placement of the window replaced this one by then.
    pub(super) fn place(
        window: &crate::gpui::Window,
        cx: &mut crate::gpui::App,
        frame: Rect,
        _content: (f32, f32),
        ticket: super::Ticket,
    ) {
        let Some(hwnd) = hwnd(window) else {
            ticket.take();
            return;
        };
        let id = window.window_handle().window_id();
        let hwnd = hwnd.0 as isize;
        cx.spawn(async move |cx| {
            if ticket.take() && super::is_open(cx, id) {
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
    use super::{Rect, Screen, TitleBarPlacement};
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
        values32(connection, window, name, xproto::AtomEnum::CARDINAL, length)
    }

    fn values32(
        connection: &RustConnection,
        window: xproto::Window,
        name: &[u8],
        kind: xproto::AtomEnum,
        length: u32,
    ) -> Option<Vec<u32>> {
        let atom = connection.intern_atom(true, name).ok()?.reply().ok()?.atom;
        if atom == x11rb::NONE {
            return None;
        }
        let reply = connection
            .get_property(false, window, atom, kind, 0, length)
            .ok()?
            .reply()
            .ok()?;
        reply.value32().map(Iterator::collect)
    }

    /// Whether a window manager runs: the window the root's `_NET_SUPPORTING_WM_CHECK`
    /// names exists and names itself (EWMH), so it isn't one a window manager that has
    /// quit left behind.
    fn window_manager(connection: &RustConnection, root: xproto::Window) -> bool {
        let check = |window| {
            values32(
                connection,
                window,
                b"_NET_SUPPORTING_WM_CHECK",
                xproto::AtomEnum::WINDOW,
                1,
            )
            .and_then(|windows| windows.first().copied())
        };
        check(root).is_some_and(|child| check(child) == Some(child))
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

    /// Where windows open when GPUI runs on X11: the X server's work area in window
    /// points (`display_width`, the primary display's width in points, over the root
    /// window's in pixels is GPUI's scale) and where a title bar of `title_bar` points
    /// goes. A window manager puts a window's frame where the window asks to be (its
    /// gravity being north-west), the title bar below that; without one (a bare Xvfb)
    /// there is no title bar and the window's content is what opens there.
    pub(super) fn x11_opening_area(
        display_width: f32,
        title_bar: f32,
    ) -> Option<(crate::gpui::Bounds<crate::gpui::Pixels>, TitleBarPlacement)> {
        use crate::gpui::{point, px, size, Bounds};

        if crate::gpui::guess_compositor() != "X11" || display_width <= 0.0 {
            return None;
        }
        let (connection, screen) = x11rb::connect(None).ok()?;
        let root = connection.setup().roots.get(screen)?;
        let scale = f32::from(root.width_in_pixels) / display_width;
        let work = work(&connection, root);
        let height = if window_manager(&connection, root.root) {
            title_bar
        } else {
            0.0
        };
        Some((
            Bounds {
                origin: point(px(work.x / scale), px(work.y / scale)),
                size: size(px(work.width / scale), px(work.height / scale)),
            },
            TitleBarPlacement {
                height,
                above_origin: 0.0,
            },
        ))
    }

    /// Elsewhere on Linux (Wayland), where the compositor places windows itself.
    pub(super) fn title_bar(height: f32) -> TitleBarPlacement {
        TitleBarPlacement {
            height,
            above_origin: 0.0,
        }
    }

    /// The window's content on the root window, as `xwininfo` gives it: GPUI's bounds
    /// keep the place the window opened at, and GPUI itself opens it 2 pixels to the
    /// right of that.
    pub(super) fn content_origin(window: &crate::gpui::Window) -> Option<(f32, f32)> {
        let id = x11_window(window)?;
        let (connection, screen) = x11rb::connect(None).ok()?;
        let root = connection.setup().roots.get(screen)?;
        let at = connection
            .translate_coordinates(id, root.root, 0, 0)
            .ok()?
            .reply()
            .ok()?;
        let scale = window.scale_factor();
        Some((f32::from(at.dst_x) / scale, f32::from(at.dst_y) / scale))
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
    /// content to `content`. GPUI follows the `ConfigureNotify` the server sends it. The
    /// placement is made now: `ticket` is taken at once.
    pub(super) fn place(
        window: &mut crate::gpui::Window,
        _cx: &mut crate::gpui::App,
        frame: Rect,
        content: (f32, f32),
        ticket: super::Ticket,
    ) {
        if !ticket.take() {
            return;
        }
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
    use super::{Rect, Screen, TitleBarPlacement};

    pub(super) fn title_bar(height: f32) -> TitleBarPlacement {
        TitleBarPlacement {
            height,
            above_origin: 0.0,
        }
    }

    pub(super) fn content_origin(_window: &crate::gpui::Window) -> Option<(f32, f32)> {
        None
    }

    pub(super) fn screen(_window: &crate::gpui::Window) -> Option<Screen> {
        None
    }

    pub(super) fn set_minimum_size(_window: &crate::gpui::Window, _width: f32, _height: f32) {}

    pub(super) fn place(
        window: &mut crate::gpui::Window,
        _cx: &mut crate::gpui::App,
        _frame: Rect,
        content: (f32, f32),
        ticket: super::Ticket,
    ) {
        if !ticket.take() {
            return;
        }
        window.resize(crate::gpui::size(
            crate::gpui::px(content.0),
            crate::gpui::px(content.1),
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::{
        decoding, fitting_minimum, grown, points, room, valid, Fit, Placement, Rect, Scaling,
    };
    use crate::window::Allowance;

    /// An 8-point margin and a 40-point title bar, at a scale of 1.
    const ALLOWANCE: Allowance = Allowance {
        margin: 8.0,
        title_bar: 40.0,
    };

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
    fn a_minimum_is_kept_to_the_work_area_less_the_allowance() {
        assert_eq!(Allowance::new(false), ALLOWANCE);
        // A 30-point title bar over 1000 x 700 of content, on a 1600 x 1000 work area:
        // room for the allowance's 40-point title bar, the larger, and its margins.
        let frame = rect(100.0, 50.0, 1000.0, 730.0);
        let work = rect(0.0, 0.0, 1600.0, 1000.0);
        assert_eq!(
            fitting_minimum(frame, (1000.0, 700.0), (900.0, 600.0), work, ALLOWANCE),
            (900.0, 600.0)
        );
        assert_eq!(
            fitting_minimum(frame, (1000.0, 700.0), (1575.0, 1050.0), work, ALLOWANCE),
            (1575.0, 944.0)
        );
        assert_eq!(
            fitting_minimum(frame, (1000.0, 700.0), (2000.0, 1200.0), work, ALLOWANCE),
            (1584.0, 944.0)
        );

        // A taller title bar than the allowance's takes its own room.
        let tall = rect(100.0, 50.0, 1000.0, 745.0);
        assert_eq!(
            fitting_minimum(tall, (1000.0, 700.0), (2000.0, 1200.0), work, ALLOWANCE),
            (1584.0, 939.0)
        );

        // No decorations at all (no window manager): the room a window opening there
        // leaves, not the whole work area.
        let bare = rect(8.0, 28.0, 1000.0, 700.0);
        assert_eq!(
            fitting_minimum(bare, (1000.0, 700.0), (2000.0, 1200.0), work, ALLOWANCE),
            (1584.0, 944.0)
        );
        // A window drawing its own chrome leaves only the margins.
        assert_eq!(
            fitting_minimum(
                bare,
                (1000.0, 700.0),
                (2000.0, 1200.0),
                work,
                Allowance::new(true)
            ),
            (1584.0, 984.0)
        );
    }

    #[test]
    fn a_window_grows_to_its_minimum_and_moves_back_into_the_work_area() {
        let work = rect(0.0, 30.0, 1600.0, 970.0);
        // Large enough already: it stays as it is.
        let frame = rect(160.0, 100.0, 1280.0, 830.0);
        assert_eq!(
            grown(frame, (1280.0, 800.0), (900.0, 600.0), work, 8.0),
            None
        );

        // 1.75 times 900 x 600, kept to the work area (970 high less the 40-point title
        // bar and the margins): its top-left corner moves just enough to keep all of it 8
        // points in from the work area's edges.
        let minimum = fitting_minimum(frame, (1280.0, 800.0), (1575.0, 1050.0), work, ALLOWANCE);
        assert_eq!(
            grown(frame, (1280.0, 800.0), minimum, work, 8.0),
            Some((rect(17.0, 48.0, 1575.0, 944.0), (1575.0, 914.0)))
        );

        // Room to grow where it is: it keeps its place, even at the work area's edge.
        let small = rect(10.0, 40.0, 400.0, 330.0);
        assert_eq!(
            grown(small, (400.0, 300.0), (500.0, 400.0), work, 8.0),
            Some((rect(10.0, 40.0, 500.0, 430.0), (500.0, 400.0)))
        );
        let edge = rect(0.0, 30.0, 400.0, 330.0);
        assert_eq!(
            grown(edge, (400.0, 300.0), (500.0, 400.0), work, 8.0),
            Some((rect(0.0, 30.0, 500.0, 430.0), (500.0, 400.0)))
        );
    }

    #[test]
    fn growing_on_a_bare_x_server_leaves_the_room_opening_does() {
        // Xvfb, 1280 x 800 and no window manager: a window opened at 1.5 is 1264 x 744 at
        // (8, 28). At 2.0 its 1800 x 1200 minimum is kept to that room: it doesn't grow
        // to fill the screen.
        let work = rect(0.0, 0.0, 1280.0, 800.0);
        let frame = rect(8.0, 28.0, 1264.0, 744.0);
        let minimum = fitting_minimum(frame, (1264.0, 744.0), (1800.0, 1200.0), work, ALLOWANCE);
        assert_eq!(minimum, (1264.0, 744.0));
        assert_eq!(grown(frame, (1264.0, 744.0), minimum, work, 8.0), None);

        // A smaller window centered there grows to the same room, 8 pixels in from the
        // screen's edges it would have crossed.
        let small = rect(440.0, 250.0, 400.0, 300.0);
        let minimum = fitting_minimum(small, (400.0, 300.0), (1800.0, 1200.0), work, ALLOWANCE);
        assert_eq!(
            grown(small, (400.0, 300.0), minimum, work, 8.0),
            Some((rect(8.0, 48.0, 1264.0, 744.0), (1264.0, 744.0)))
        );
    }

    /// What a window with a 30-point title bar must fit on `work` with a `minimum`
    /// content, at a display scale of `scale`.
    fn fit(minimum: (f32, f32), work: Rect, scale: f32) -> Fit {
        let allowance = ALLOWANCE.scaled(scale);
        let room = room(
            rect(0.0, 0.0, 100.0, 130.0),
            (100.0, 100.0),
            work,
            allowance,
        );
        Fit {
            minimum: (minimum.0.min(room.0), minimum.1.min(room.1)),
            work,
            margin: allowance.margin,
        }
    }

    /// Rescales the window and makes the placement at once, as X11 does.
    fn made(scaling: &mut Scaling, now: Placement, scale: f32, fit: Fit) -> Option<Placement> {
        let (placement, ticket) = scaling.rescale(now, scale, fit)?;
        assert!(ticket.take());
        Some(placement)
    }

    /// A 2560 x 1392 work area, a 30-point title bar over 1280 x 800 of content and a
    /// 900 x 600 minimum, as on Windows in #48; at a UI scale of 2 it grows to 1800 x 1200,
    /// moving up to stay in the work area.
    const WORK: Rect = Rect {
        x: 0.0,
        y: 0.0,
        width: 2560.0,
        height: 1392.0,
    };
    const BEFORE: Placement = (
        Rect {
            x: 640.0,
            y: 281.0,
            width: 1280.0,
            height: 830.0,
        },
        (1280.0, 800.0),
    );
    const GROWN: Placement = (
        Rect {
            x: 640.0,
            y: 154.0,
            width: 1800.0,
            height: 1230.0,
        },
        (1800.0, 1200.0),
    );

    #[test]
    fn a_window_the_scale_grew_goes_back_when_the_scale_drops() {
        let mut scaling = Scaling::default();
        assert_eq!(
            made(&mut scaling, BEFORE, 1.0, fit((1800.0, 1200.0), WORK, 1.0)),
            Some(GROWN)
        );
        // Setting 2 again changes nothing.
        assert_eq!(
            made(&mut scaling, GROWN, 1.0, fit((1800.0, 1200.0), WORK, 1.0)),
            None
        );

        // At 1.5 it is still larger than before: grown from before to 1350 x 900, where
        // it was.
        let between = (rect(640.0, 281.0, 1350.0, 930.0), (1350.0, 900.0));
        assert_eq!(
            made(&mut scaling, GROWN, 1.0, fit((1350.0, 900.0), WORK, 1.0)),
            Some(between)
        );
        // Back at 1: its size and place from before, and nothing left to go back to.
        assert_eq!(
            made(&mut scaling, between, 1.0, fit((900.0, 600.0), WORK, 1.0)),
            Some(BEFORE)
        );
        assert_eq!(
            made(&mut scaling, BEFORE, 1.0, fit((900.0, 600.0), WORK, 1.0)),
            None
        );
    }

    #[test]
    fn a_window_the_user_resized_or_moved_since_stays_as_it_is() {
        let at_1 = fit((900.0, 600.0), WORK, 1.0);
        let at_2 = fit((1800.0, 1200.0), WORK, 1.0);

        // Resized after the growth: back at 1 it keeps the user's size and place. At 2
        // again it grows from there, and goes back to it at 1.
        let mut scaling = Scaling::default();
        made(&mut scaling, BEFORE, 1.0, at_2);
        let resized = (rect(640.0, 154.0, 1500.0, 1100.0), (1500.0, 1070.0));
        assert_eq!(made(&mut scaling, resized, 1.0, at_1), None);
        let grown = (rect(640.0, 154.0, 1800.0, 1230.0), (1800.0, 1200.0));
        assert_eq!(made(&mut scaling, resized, 1.0, at_2), Some(grown));
        assert_eq!(made(&mut scaling, grown, 1.0, at_1), Some(resized));

        // Moved: the same.
        let mut scaling = Scaling::default();
        made(&mut scaling, BEFORE, 1.0, at_2);
        let moved = (rect(100.0, 100.0, 1800.0, 1230.0), (1800.0, 1200.0));
        assert_eq!(made(&mut scaling, moved, 1.0, at_1), None);

        // A pixel of rounding is no move.
        let mut scaling = Scaling::default();
        made(&mut scaling, BEFORE, 1.0, at_2);
        let rounded = (rect(640.5, 154.0, 1800.0, 1229.0), (1800.0, 1199.0));
        assert_eq!(made(&mut scaling, rounded, 1.0, at_1), Some(BEFORE));

        // A window the scale never grew isn't moved, even partly off the work area.
        let off = (rect(-100.0, 50.0, 1000.0, 630.0), (1000.0, 600.0));
        assert_eq!(made(&mut Scaling::default(), off, 1.0, at_1), None);
    }

    #[test]
    fn a_placement_replaced_before_it_is_made_is_never_made() {
        let at_1 = fit((900.0, 600.0), WORK, 1.0);
        let at_2 = fit((1800.0, 1200.0), WORK, 1.0);

        // macOS and Windows make a placement after the window update asking for it. Back
        // at 1 before the growth was made: the window, still as it was, counts as grown
        // and goes back, and the growth is never made.
        let mut scaling = Scaling::default();
        let (growth, growing) = scaling.rescale(BEFORE, 1.0, at_2).expect("it grows");
        assert_eq!(growth, GROWN);
        let (back, going_back) = scaling.rescale(BEFORE, 1.0, at_1).expect("it goes back");
        assert_eq!(back, BEFORE);
        assert!(!growing.take());
        assert!(going_back.take());
        assert_eq!(made(&mut scaling, BEFORE, 1.0, at_1), None);

        // 2 twice before the growth is made: one placement, made.
        let (_growth, growing) = scaling.rescale(BEFORE, 1.0, at_2).expect("it grows");
        assert!(scaling.rescale(BEFORE, 1.0, at_2).is_none());
        assert!(growing.take());
        assert_eq!(made(&mut scaling, GROWN, 1.0, at_1), Some(BEFORE));
    }

    #[test]
    fn a_new_display_scale_is_no_user_resize() {
        // Grown at a display scale of 1 on a 3840 x 2088 work area. The display goes to
        // 1.5: Windows makes the window 1.5 times larger (its title bar 45 pixels),
        // keeping its top-left corner.
        let work = rect(0.0, 0.0, 3840.0, 2088.0);
        let mut scaling = Scaling::default();
        let grown = (rect(640.0, 281.0, 1800.0, 1230.0), (1800.0, 1200.0));
        assert_eq!(
            made(&mut scaling, BEFORE, 1.0, fit((1800.0, 1200.0), work, 1.0)),
            Some(grown)
        );
        let rescaled = (rect(640.0, 281.0, 2700.0, 1845.0), (2700.0, 1800.0));

        // Back at a UI scale of 1 (a 1350 x 900 pixel minimum now): the size from before
        // in the new pixels, with the title bar it has now.
        let back = (rect(640.0, 281.0, 1920.0, 1245.0), (1920.0, 1200.0));
        let at_1 = fit((1350.0, 900.0), work, 1.5);
        assert_eq!(made(&mut scaling, rescaled, 1.5, at_1), Some(back));

        // Resized by the user as well: it stays.
        let mut scaling = Scaling::default();
        made(&mut scaling, BEFORE, 1.0, fit((1800.0, 1200.0), work, 1.0));
        let resized = (rect(640.0, 281.0, 2400.0, 1645.0), (2400.0, 1600.0));
        assert_eq!(made(&mut scaling, resized, 1.5, at_1), None);

        // Dragged to a screen of another scale, Windows resizing it by the DPI on the way:
        // the user moved it, and it stays.
        let mut scaling = Scaling::default();
        made(&mut scaling, BEFORE, 1.0, fit((1800.0, 1200.0), work, 1.0));
        let moved = (rect(1000.0, 100.0, 2700.0, 1845.0), (2700.0, 1800.0));
        assert_eq!(made(&mut scaling, moved, 1.5, at_1), None);
    }

    #[test]
    fn a_window_goes_back_to_what_the_work_area_holds_now() {
        // Grown, then the work area shrank to 700 high (a taller taskbar, another screen
        // setup): back at 1 its earlier size is cut to the work area's height with its
        // title bar, and its place kept inside.
        let short = rect(0.0, 0.0, 2560.0, 700.0);
        let mut scaling = Scaling::default();
        made(&mut scaling, BEFORE, 1.0, fit((1800.0, 1200.0), WORK, 1.0));
        assert_eq!(
            made(&mut scaling, GROWN, 1.0, fit((900.0, 600.0), short, 1.0)),
            Some((rect(640.0, 0.0, 1280.0, 700.0), (1280.0, 670.0)))
        );

        // At 1.5 its earlier height is still more than the work area holds: grown from
        // that cut size to the minimum's width.
        let mut scaling = Scaling::default();
        made(&mut scaling, BEFORE, 1.0, fit((1800.0, 1200.0), WORK, 1.0));
        assert_eq!(
            made(&mut scaling, GROWN, 1.0, fit((1350.0, 900.0), short, 1.0)),
            Some((rect(640.0, 0.0, 1350.0, 700.0), (1350.0, 670.0)))
        );

        // A work area that still holds it, but not where it was: moved up into it.
        let lower = rect(0.0, 0.0, 2560.0, 1000.0);
        let mut scaling = Scaling::default();
        let low = (rect(640.0, 500.0, 1280.0, 830.0), (1280.0, 800.0));
        let grown = made(&mut scaling, low, 1.0, fit((1800.0, 1200.0), WORK, 1.0));
        assert_eq!(
            made(
                &mut scaling,
                grown.expect("it grows"),
                1.0,
                fit((900.0, 600.0), lower, 1.0)
            ),
            Some((rect(640.0, 162.0, 1280.0, 830.0), (1280.0, 800.0)))
        );
    }

    #[test]
    fn a_window_that_fits_the_work_area_goes_back_exactly() {
        // macOS: a 1440 x 875 work area and a window the user made its full height, 1000
        // x 875 with a 28-point title bar: more than a window opening there gets. At 2 a
        // 1400 x 600 minimum widens it; back at 1 it is exactly as the user had it.
        let work = rect(0.0, 0.0, 1440.0, 875.0);
        let before = (rect(0.0, 0.0, 1000.0, 875.0), (1000.0, 847.0));
        let grown = (rect(0.0, 0.0, 1400.0, 875.0), (1400.0, 847.0));
        let mut scaling = Scaling::default();
        assert_eq!(
            made(&mut scaling, before, 1.0, fit((1400.0, 600.0), work, 1.0)),
            Some(grown)
        );
        assert_eq!(
            made(&mut scaling, grown, 1.0, fit((700.0, 300.0), work, 1.0)),
            Some(before)
        );
    }

    #[test]
    fn only_finite_positive_scales_are_valid() {
        assert!(valid(1.0) && valid(2.25) && valid(0.5));
        assert!(!valid(0.0) && !valid(-1.0) && !valid(f64::NAN) && !valid(f64::INFINITY));
    }
}
