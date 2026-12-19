//! Headless mode (`GPUI_HEADLESS=1`): the real platform with windows nobody sees.
//!
//! [`platform`] wraps the operating system's GPUI platform. Every window is still a real
//! platform window (text system, scale factor, GPU renderer for `render_to_image`), but it
//! is opened hidden and never shown, mapped, presented to or activated:
//!
//! - frames are requested here, on demand (GPUI's frame waker), instead of by the
//!   display link or compositor, which don't run for a window that isn't on screen;
//!   the scene is never presented (on Wayland, presenting would map the window);
//! - the operating system's input never reaches the app: the platform window's input
//!   and hover callbacks are dropped, so only input dispatched into GPUI's window
//!   (the inspector) arrives;
//! - activation is the app's own: activating a window makes it GPUI's active window and
//!   fires its activation callbacks, as a key window would, without asking the
//!   operating system; the app is never activated and, on macOS, has no Dock icon;
//! - nothing appears on the screen: system file dialogs fail (answer them with the
//!   inspector's `file_chooser`), prompts render inside the window, minimize, zoom,
//!   fullscreen, attention requests, the cursor and the system bell are left alone,
//!   and the clipboard is the process's own;
//! - the inspector's window states are simulated (`set_minimized`, `set_maximized`,
//!   `set_fullscreen`): a minimized window is inactive and draws nothing until restored,
//!   as a minimized window on screen; a maximized or fullscreen one takes its display's
//!   visible or whole size and goes back to its size before when it leaves both;
//! - nothing outside the app is opened or changed: URLs and files the app opens or
//!   reveals are not handed to the system (the display records them for the
//!   inspector's `opened`), system notifications are not posted, and the Dock menu,
//!   recent documents and URL scheme registration are left as they were.

use crate::gpui;
use futures::{channel::mpsc, StreamExt};
use gpui::{
    Action, AnyWindowHandle, BackgroundExecutor, Capslock, ClipboardItem, CursorStyle, Decorations,
    DispatchEventResult, ForegroundExecutor, GpuSpecs, Keymap, Menu, MenuItem, Modifiers,
    OwnedMenu, PathPromptOptions, Pixels, Platform, PlatformAtlas, PlatformDisplay, PlatformInput,
    PlatformInputHandler, PlatformKeyboardLayout, PlatformKeyboardMapper, PlatformTextSystem,
    PlatformWindow, Point, PromptButton, PromptLevel, RequestFrameOptions, Scene, Size,
    SystemNotification, Task, ThermalState, WindowAppearance, WindowBackgroundAppearance,
    WindowBounds, WindowButtonLayout, WindowControlArea, WindowControls, WindowDecorations,
    WindowId, WindowParams,
};
use std::{
    cell::{Cell, RefCell},
    path::{Path, PathBuf},
    rc::Rc,
    sync::Arc,
    time::{Duration, Instant},
};

/// The display link's pace: frames are drawn at most this often.
const FRAME_INTERVAL: Duration = Duration::from_micros(16_667);

/// Whether `GPUI_HEADLESS=1` asks for headless windows. Read once, when GPUI starts.
pub(crate) fn enabled() -> bool {
    std::env::var_os("GPUI_HEADLESS").is_some_and(|value| value == "1")
}

/// Wraps the operating system's platform so its windows stay off screen.
pub(crate) fn platform(inner: Rc<dyn Platform>) -> Rc<dyn Platform> {
    Rc::new(HeadlessPlatform {
        inner,
        clipboard: RefCell::default(),
        #[cfg(any(target_os = "linux", target_os = "freebsd"))]
        primary: RefCell::default(),
        #[cfg(target_os = "macos")]
        find_pasteboard: RefCell::default(),
    })
}

/// Records where injected pointer input left the mouse and which modifiers it held, so
/// GPUI reads those (not the real mouse and keyboard) when it asks the platform window.
pub(crate) fn note_input(window: WindowId, input: &PlatformInput) {
    let (position, modifiers, capslock) = match input {
        PlatformInput::MouseDown(event) => (Some(event.position), Some(event.modifiers), None),
        PlatformInput::MouseUp(event) => (Some(event.position), Some(event.modifiers), None),
        PlatformInput::MouseMove(event) => (Some(event.position), Some(event.modifiers), None),
        PlatformInput::MouseExited(event) => (Some(event.position), Some(event.modifiers), None),
        PlatformInput::ScrollWheel(event) => (Some(event.position), Some(event.modifiers), None),
        PlatformInput::Touch(event) => (Some(event.position), None, None),
        PlatformInput::FileDrop(
            gpui::FileDropEvent::Entered { position, .. }
            | gpui::FileDropEvent::Pending { position }
            | gpui::FileDropEvent::Submit { position },
        ) => (Some(*position), None, None),
        PlatformInput::ModifiersChanged(event) => {
            (None, Some(event.modifiers), Some(event.capslock))
        }
        _ => return,
    };
    if let Some(window) = find(window) {
        if let Some(position) = position {
            window.mouse.set(position);
        }
        if let Some(modifiers) = modifiers {
            window.modifiers.set(modifiers);
        }
        if let Some(capslock) = capslock {
            window.capslock.set(capslock);
        }
    }
}

thread_local! {
    /// Open headless windows in activation order: the active one, if any, is last.
    static WINDOWS: RefCell<Vec<Rc<WindowShared>>> = const { RefCell::new(Vec::new()) };
}

fn find(id: WindowId) -> Option<Rc<WindowShared>> {
    WINDOWS.with_borrow(|windows| {
        windows
            .iter()
            .find(|window| window.handle.window_id() == id)
            .cloned()
    })
}

/// Makes `id` the active window (and every other one inactive) on a later turn of the
/// main loop, as the operating system reports a key window change after the call that
/// caused it, when nothing is borrowing the app.
fn activate_later(executor: &ForegroundExecutor, id: WindowId) {
    executor
        .spawn(async move {
            let changes = WINDOWS.with_borrow_mut(|windows| {
                let Some(index) = windows
                    .iter()
                    .position(|window| window.handle.window_id() == id)
                else {
                    return Vec::new();
                };
                let window = windows.remove(index);
                windows.push(window);
                windows
                    .iter()
                    .filter_map(|window| {
                        let active = window.handle.window_id() == id;
                        (window.active.get() != active).then(|| (window.clone(), active))
                    })
                    .collect::<Vec<_>>()
            });
            // Deactivations first, as the platforms report them.
            for (window, active) in changes.iter().filter(|(_, active)| !active) {
                window.set_active(*active);
            }
            for (window, active) in changes.iter().filter(|(_, active)| *active) {
                window.set_active(*active);
            }
        })
        .detach();
}

/// Makes `id` inactive on a later turn of the main loop, as the operating system reports
/// a window it minimized losing key status.
fn deactivate_later(executor: &ForegroundExecutor, id: WindowId) {
    executor
        .spawn(async move {
            if let Some(window) = find(id).filter(|window| window.active.get()) {
                window.set_active(false);
            }
        })
        .detach();
}

/// The window states a headless window simulates.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(crate) struct SimulatedState {
    pub(crate) minimized: bool,
    pub(crate) maximized: bool,
    pub(crate) fullscreen: bool,
}

/// The simulated state of headless window `id`; `None` for a window that isn't one.
pub(crate) fn state(id: WindowId) -> Option<SimulatedState> {
    find(id).map(|window| window.state.get())
}

/// Minimizes or restores headless window `id`: a minimized window goes inactive and draws
/// nothing (a frame asked for meanwhile is drawn when it is restored); a restored one
/// becomes the active window again.
pub(crate) fn set_minimized(id: WindowId, minimized: bool) -> Result<(), String> {
    let window = find(id).ok_or("unknown_window")?;
    let mut state = window.state.get();
    if state.minimized == minimized {
        return Ok(());
    }
    state.minimized = minimized;
    window.state.set(state);
    if minimized {
        deactivate_later(&window.executor, id);
    } else {
        if window.frame_wanted.take() {
            let _ = window.wake.unbounded_send(());
        }
        activate_later(&window.executor, id);
    }
    Ok(())
}

/// Maximizes or unmaximizes headless window `window`.
pub(crate) fn set_maximized(
    window: &mut gpui::Window,
    cx: &gpui::App,
    maximized: bool,
) -> Result<(), String> {
    change_size_state(window, cx, |state| state.maximized = maximized)
}

/// Makes headless window `window` fullscreen or not.
pub(crate) fn set_fullscreen(
    window: &mut gpui::Window,
    cx: &gpui::App,
    fullscreen: bool,
) -> Result<(), String> {
    change_size_state(window, cx, |state| state.fullscreen = fullscreen)
}

/// Changes the maximized or fullscreen state and resizes the window as it changes: to its
/// display's whole size (fullscreen) or visible size (maximized), else back to the size it
/// had before it left the normal state.
fn change_size_state(
    window: &mut gpui::Window,
    cx: &gpui::App,
    change: impl FnOnce(&mut SimulatedState),
) -> Result<(), String> {
    let shared = find(window.window_handle().window_id()).ok_or("unknown_window")?;
    let before = shared.state.get();
    let mut state = before;
    change(&mut state);
    if state == before {
        return Ok(());
    }
    let normal = |state: SimulatedState| !state.maximized && !state.fullscreen;
    if normal(before) {
        shared.restore_size.set(Some(window.viewport_size()));
    }
    let display = window.display(cx);
    let size = if state.fullscreen {
        display.map(|display| display.bounds().size)
    } else if state.maximized {
        display.map(|display| display.visible_bounds().size)
    } else {
        shared.restore_size.take()
    };
    shared.state.set(state);
    if let Some(size) = size {
        window.resize(size);
    }
    Ok(())
}

/// What a headless window shares with the app-wide window list.
struct WindowShared {
    handle: AnyWindowHandle,
    active: Cell<bool>,
    on_active_status_change: RefCell<Option<ActiveStatusCallback>>,
    mouse: Cell<Point<Pixels>>,
    modifiers: Cell<Modifiers>,
    capslock: Cell<Capslock>,
    state: Cell<SimulatedState>,
    /// The content size before the window was maximized or made fullscreen.
    restore_size: Cell<Option<Size<Pixels>>>,
    /// A frame was asked for while the window was minimized.
    frame_wanted: Cell<bool>,
    wake: mpsc::UnboundedSender<()>,
    executor: ForegroundExecutor,
}

impl WindowShared {
    /// Asks for a frame, unless the window is minimized: then once it is restored.
    fn wake(&self) {
        if self.state.get().minimized {
            self.frame_wanted.set(true);
        } else {
            let _ = self.wake.unbounded_send(());
        }
    }

    fn set_active(&self, active: bool) {
        self.active.set(active);
        // Called without the borrow held: GPUI's callback may ask this window anything.
        let callback = self.on_active_status_change.borrow_mut().take();
        if let Some(mut callback) = callback {
            callback(active);
            self.on_active_status_change
                .borrow_mut()
                .get_or_insert(callback);
        }
    }
}

type FrameCallback = Rc<RefCell<Option<Box<dyn FnMut(RequestFrameOptions)>>>>;
type ActiveStatusCallback = Box<dyn FnMut(bool)>;

struct HeadlessPlatform {
    inner: Rc<dyn Platform>,
    clipboard: RefCell<Option<ClipboardItem>>,
    #[cfg(any(target_os = "linux", target_os = "freebsd"))]
    primary: RefCell<Option<ClipboardItem>>,
    #[cfg(target_os = "macos")]
    find_pasteboard: RefCell<Option<ClipboardItem>>,
}

fn no_dialog<T: 'static>() -> futures::channel::oneshot::Receiver<gpui::Result<T>> {
    let (sender, receiver) = futures::channel::oneshot::channel();
    let _ = sender.send(Err(anyhow::anyhow!(
        "headless: no system file dialog is shown; queue an answer with the inspector's file_chooser"
    )));
    receiver
}

impl Platform for HeadlessPlatform {
    fn background_executor(&self) -> BackgroundExecutor {
        self.inner.background_executor()
    }

    fn foreground_executor(&self) -> ForegroundExecutor {
        self.inner.foreground_executor()
    }

    fn text_system(&self) -> Arc<dyn PlatformTextSystem> {
        self.inner.text_system()
    }

    fn run(&self, on_finish_launching: Box<dyn 'static + FnOnce()>) {
        self.inner.run(Box::new(move || {
            #[cfg(target_os = "macos")]
            leave_the_dock();
            on_finish_launching();
        }));
    }

    fn quit(&self) {
        self.inner.quit();
    }

    fn restart(&self, binary_path: Option<PathBuf>, arguments: Vec<std::ffi::OsString>) {
        self.inner.restart(binary_path, arguments);
    }

    fn activate(&self, _ignoring_other_apps: bool) {}

    fn hide(&self) {}

    fn hide_other_apps(&self) {}

    fn unhide_other_apps(&self) {}

    fn displays(&self) -> Vec<Rc<dyn PlatformDisplay>> {
        self.inner.displays()
    }

    fn primary_display(&self) -> Option<Rc<dyn PlatformDisplay>> {
        self.inner.primary_display()
    }

    fn active_window(&self) -> Option<AnyWindowHandle> {
        WINDOWS.with_borrow(|windows| {
            windows
                .last()
                .filter(|window| window.active.get())
                .map(|window| window.handle)
        })
    }

    fn window_stack(&self) -> Option<Vec<AnyWindowHandle>> {
        Some(
            WINDOWS
                .with_borrow(|windows| windows.iter().rev().map(|window| window.handle).collect()),
        )
    }

    fn is_screen_capture_supported(&self) -> bool {
        self.inner.is_screen_capture_supported()
    }

    fn screen_capture_sources(
        &self,
    ) -> futures::channel::oneshot::Receiver<anyhow::Result<Vec<Rc<dyn gpui::ScreenCaptureSource>>>>
    {
        self.inner.screen_capture_sources()
    }

    fn open_window(
        &self,
        handle: AnyWindowHandle,
        mut options: WindowParams,
    ) -> anyhow::Result<Box<dyn PlatformWindow>> {
        options.show = false;
        options.focus = false;
        #[cfg(target_os = "windows")]
        let bounds = options.bounds;
        let inner = self.inner.open_window(handle, options)?;
        // gpui_windows creates windows at `CW_USEDEFAULT` and places them when first shown.
        #[cfg(target_os = "windows")]
        win32::set_client_bounds(
            inner.get_raw_handle(),
            Some(bounds.origin),
            bounds.size,
            inner.scale_factor(),
        );

        let executor = self.inner.foreground_executor();
        let request_frame: FrameCallback = Rc::default();
        let (wake, wakes) = mpsc::unbounded();
        let shared = Rc::new(WindowShared {
            handle,
            active: Cell::new(false),
            on_active_status_change: RefCell::default(),
            mouse: Cell::new(Point::default()),
            modifiers: Cell::new(Modifiers::default()),
            capslock: Cell::new(Capslock::default()),
            state: Cell::default(),
            restore_size: Cell::default(),
            frame_wanted: Cell::new(false),
            wake,
            executor: executor.clone(),
        });
        WINDOWS.with_borrow_mut(|windows| windows.push(shared.clone()));

        let frames = executor.spawn(request_frames(
            wakes,
            request_frame.clone(),
            self.inner.background_executor(),
        ));
        // A window opened with focus becomes the key window once it is on screen.
        activate_later(&executor, handle.window_id());

        Ok(Box::new(HeadlessWindow {
            inner,
            shared,
            request_frame,
            executor,
            _frames: frames,
        }))
    }

    fn window_appearance(&self) -> WindowAppearance {
        self.inner.window_appearance()
    }

    fn set_window_appearance(&self, appearance: Option<WindowAppearance>) {
        self.inner.set_window_appearance(appearance);
    }

    fn button_layout(&self) -> Option<WindowButtonLayout> {
        self.inner.button_layout()
    }

    // A browser, mail client or other handler would open on the person's screen.
    fn open_url(&self, _url: &str) {}

    fn on_open_urls(&self, callback: Box<dyn FnMut(Vec<String>)>) {
        self.inner.on_open_urls(callback);
    }

    // Would make this app the system's handler for the scheme.
    fn register_url_scheme(&self, _scheme: &str) -> Task<anyhow::Result<()>> {
        Task::ready(Ok(()))
    }

    fn prompt_for_paths(
        &self,
        _options: PathPromptOptions,
    ) -> futures::channel::oneshot::Receiver<anyhow::Result<Option<Vec<PathBuf>>>> {
        no_dialog()
    }

    fn prompt_for_new_path(
        &self,
        _directory: &Path,
        _suggested_name: Option<&str>,
    ) -> futures::channel::oneshot::Receiver<anyhow::Result<Option<PathBuf>>> {
        no_dialog()
    }

    fn can_select_mixed_files_and_dirs(&self) -> bool {
        self.inner.can_select_mixed_files_and_dirs()
    }

    // The file manager would show it.
    fn reveal_path(&self, _path: &Path) {}

    // Its default application would open it.
    fn open_with_system(&self, _path: &Path) {}

    fn on_quit(&self, callback: Box<dyn FnMut() -> bool>) {
        self.inner.on_quit(callback);
    }

    fn on_reopen(&self, callback: Box<dyn FnMut()>) {
        self.inner.on_reopen(callback);
    }

    fn on_system_wake(&self, callback: Box<dyn FnMut()>) {
        self.inner.on_system_wake(callback);
    }

    fn set_menus(&self, menus: Vec<Menu>, keymap: &Keymap) {
        self.inner.set_menus(menus, keymap);
    }

    fn get_menus(&self) -> Option<Vec<OwnedMenu>> {
        self.inner.get_menus()
    }

    // There is no Dock icon to hold it; on Windows it would rewrite the jump list.
    fn set_dock_menu(&self, _menu: Vec<MenuItem>, _keymap: &Keymap) {}

    fn add_recent_document(&self, _path: &Path) {}

    fn show_system_notification(&self, _notification: SystemNotification) {}

    fn dismiss_system_notification(&self, _tag: &str) {}

    fn on_app_menu_action(&self, callback: Box<dyn FnMut(&dyn Action)>) {
        self.inner.on_app_menu_action(callback);
    }

    fn on_will_open_app_menu(&self, callback: Box<dyn FnMut()>) {
        self.inner.on_will_open_app_menu(callback);
    }

    fn on_validate_app_menu_command(&self, callback: Box<dyn FnMut(&dyn Action) -> bool>) {
        self.inner.on_validate_app_menu_command(callback);
    }

    fn thermal_state(&self) -> ThermalState {
        self.inner.thermal_state()
    }

    fn on_thermal_state_change(&self, callback: Box<dyn FnMut()>) {
        self.inner.on_thermal_state_change(callback);
    }

    fn set_app_identity(&self, identifier: &str, name: &str) {
        self.inner.set_app_identity(identifier, name);
    }

    fn compositor_name(&self) -> &'static str {
        self.inner.compositor_name()
    }

    fn app_path(&self) -> anyhow::Result<PathBuf> {
        self.inner.app_path()
    }

    fn path_for_auxiliary_executable(&self, name: &str) -> anyhow::Result<PathBuf> {
        self.inner.path_for_auxiliary_executable(name)
    }

    fn set_cursor_style(&self, _style: CursorStyle) {}

    fn hide_cursor_until_mouse_moves(&self) {}

    fn is_cursor_visible(&self) -> bool {
        true
    }

    fn should_auto_hide_scrollbars(&self) -> bool {
        self.inner.should_auto_hide_scrollbars()
    }

    fn read_from_clipboard(&self) -> Option<ClipboardItem> {
        self.clipboard.borrow().clone()
    }

    fn write_to_clipboard(&self, item: ClipboardItem) {
        self.clipboard.replace(Some(item));
    }

    #[cfg(any(target_os = "linux", target_os = "freebsd"))]
    fn read_from_primary(&self) -> Option<ClipboardItem> {
        self.primary.borrow().clone()
    }

    #[cfg(any(target_os = "linux", target_os = "freebsd"))]
    fn write_to_primary(&self, item: ClipboardItem) {
        self.primary.replace(Some(item));
    }

    #[cfg(target_os = "macos")]
    fn read_from_find_pasteboard(&self) -> Option<ClipboardItem> {
        self.find_pasteboard.borrow().clone()
    }

    #[cfg(target_os = "macos")]
    fn write_to_find_pasteboard(&self, item: ClipboardItem) {
        self.find_pasteboard.replace(Some(item));
    }

    fn write_credentials(
        &self,
        url: &str,
        username: &str,
        password: &[u8],
    ) -> Task<anyhow::Result<()>> {
        self.inner.write_credentials(url, username, password)
    }

    fn read_credentials(&self, url: &str) -> Task<anyhow::Result<Option<(String, Vec<u8>)>>> {
        self.inner.read_credentials(url)
    }

    fn delete_credentials(&self, url: &str) -> Task<anyhow::Result<()>> {
        self.inner.delete_credentials(url)
    }

    fn keyboard_layout(&self) -> Box<dyn PlatformKeyboardLayout> {
        self.inner.keyboard_layout()
    }

    fn keyboard_mapper(&self) -> Rc<dyn PlatformKeyboardMapper> {
        self.inner.keyboard_mapper()
    }

    fn on_keyboard_layout_change(&self, callback: Box<dyn FnMut()>) {
        self.inner.on_keyboard_layout_change(callback);
    }
}

/// Without a Dock icon (and so without the menu bar or app switcher entry) the app can't
/// be brought forward by the person at the machine. GPUI makes the app a regular one as
/// it finishes launching, just before this runs.
#[cfg(target_os = "macos")]
fn leave_the_dock() {
    use objc::{class, msg_send, runtime::Object, sel, sel_impl};

    /// `NSApplicationActivationPolicyAccessory`.
    const ACCESSORY: isize = 1;
    unsafe {
        let app: *mut Object = msg_send![class!(NSApplication), sharedApplication];
        let _: objc::runtime::BOOL = msg_send![app, setActivationPolicy: ACCESSORY];
    }
}

#[cfg(target_os = "windows")]
mod win32 {
    use super::{Pixels, Point, Size};
    use windows::Win32::{
        Foundation::{HWND, RECT},
        UI::WindowsAndMessaging::{
            GetClientRect, GetWindowRect, SetWindowPos, SET_WINDOW_POS_FLAGS, SWP_NOACTIVATE,
            SWP_NOMOVE, SWP_NOZORDER,
        },
    };

    /// Gives a hidden window a client area of `size` (at `origin`, if given) without
    /// showing or activating it. The window's `WM_SIZE` and `WM_MOVE` then update gpui's
    /// bounds, content size and renderer as for a shown window.
    pub(super) fn set_client_bounds(
        hwnd: HWND,
        origin: Option<Point<Pixels>>,
        size: Size<Pixels>,
        scale_factor: f32,
    ) {
        let size = size.to_device_pixels(scale_factor);
        let (x, y, keep_place) = match origin {
            Some(origin) => (
                (f32::from(origin.x) * scale_factor).round() as i32,
                (f32::from(origin.y) * scale_factor).round() as i32,
                SET_WINDOW_POS_FLAGS(0),
            ),
            None => (0, 0, SWP_NOMOVE),
        };
        // The frame around the client area is known once the window has a size: size the
        // window, measure, then size it again with the frame added.
        for _ in 0..2 {
            let (frame_width, frame_height) = frame(hwnd);
            unsafe {
                let _ = SetWindowPos(
                    hwnd,
                    None,
                    x,
                    y,
                    size.width.0 + frame_width,
                    size.height.0 + frame_height,
                    keep_place | SWP_NOZORDER | SWP_NOACTIVATE,
                );
            }
        }
    }

    /// The window's size beyond its client area, or none while it has no usable size.
    fn frame(hwnd: HWND) -> (i32, i32) {
        let (mut window, mut client) = (RECT::default(), RECT::default());
        unsafe {
            if GetWindowRect(hwnd, &mut window).is_err()
                || GetClientRect(hwnd, &mut client).is_err()
            {
                return (0, 0);
            }
        }
        let width = (window.right - window.left) - (client.right - client.left);
        let height = (window.bottom - window.top) - (client.bottom - client.top);
        (width.max(0), height.max(0))
    }
}

/// Requests a frame whenever GPUI wakes the window (it became dirty, or wants another
/// frame for an animation or a next-frame callback), at most once per frame interval.
async fn request_frames(
    mut wakes: mpsc::UnboundedReceiver<()>,
    request_frame: FrameCallback,
    timer: BackgroundExecutor,
) {
    let mut last_frame: Option<Instant> = None;
    while wakes.next().await.is_some() {
        if let Some(since) = last_frame.map(|last| last.elapsed()) {
            if since < FRAME_INTERVAL {
                timer.timer(FRAME_INTERVAL - since).await;
            }
        }
        while wakes.try_recv().is_ok() {}
        last_frame = Some(Instant::now());

        let callback = request_frame.borrow_mut().take();
        if let Some(mut callback) = callback {
            callback(RequestFrameOptions::default());
            request_frame.borrow_mut().get_or_insert(callback);
        }
    }
}

struct HeadlessWindow {
    inner: Box<dyn PlatformWindow>,
    shared: Rc<WindowShared>,
    request_frame: FrameCallback,
    executor: ForegroundExecutor,
    _frames: Task<()>,
}

impl Drop for HeadlessWindow {
    fn drop(&mut self) {
        let id = self.shared.handle.window_id();
        let next = WINDOWS.with_borrow_mut(|windows| {
            windows.retain(|window| window.handle.window_id() != id);
            self.shared
                .active
                .get()
                .then(|| windows.last().map(|window| window.handle.window_id()))
                .flatten()
        });
        // The next window in line becomes key when the active one closes.
        if let Some(next) = next {
            activate_later(&self.executor, next);
        }
    }
}

impl raw_window_handle::HasWindowHandle for HeadlessWindow {
    fn window_handle(
        &self,
    ) -> Result<raw_window_handle::WindowHandle<'_>, raw_window_handle::HandleError> {
        self.inner.window_handle()
    }
}

impl raw_window_handle::HasDisplayHandle for HeadlessWindow {
    fn display_handle(
        &self,
    ) -> Result<raw_window_handle::DisplayHandle<'_>, raw_window_handle::HandleError> {
        self.inner.display_handle()
    }
}

impl PlatformWindow for HeadlessWindow {
    fn bounds(&self) -> gpui::Bounds<Pixels> {
        self.inner.bounds()
    }

    fn is_maximized(&self) -> bool {
        self.shared.state.get().maximized
    }

    /// The simulated state, with the bounds the window goes back to.
    fn window_bounds(&self) -> WindowBounds {
        let state = self.shared.state.get();
        let restore = || {
            let mut bounds = self.inner.bounds();
            if let Some(size) = self.shared.restore_size.get() {
                bounds.size = size;
            }
            bounds
        };
        if state.fullscreen {
            WindowBounds::Fullscreen(restore())
        } else if state.maximized {
            WindowBounds::Maximized(restore())
        } else {
            self.inner.window_bounds()
        }
    }

    fn content_size(&self) -> Size<Pixels> {
        self.inner.content_size()
    }

    #[cfg(not(target_os = "windows"))]
    fn resize(&mut self, size: Size<Pixels>) {
        self.inner.resize(size);
    }

    /// gpui_windows resizes with `SetWindowPos` without `SWP_NOACTIVATE`, which may
    /// activate the hidden window; this resizes it the same way without activating it.
    #[cfg(target_os = "windows")]
    fn resize(&mut self, size: Size<Pixels>) {
        win32::set_client_bounds(
            self.inner.get_raw_handle(),
            None,
            size,
            self.inner.scale_factor(),
        );
    }

    fn scale_factor(&self) -> f32 {
        self.inner.scale_factor()
    }

    fn appearance(&self) -> WindowAppearance {
        self.inner.appearance()
    }

    fn display(&self) -> Option<Rc<dyn PlatformDisplay>> {
        self.inner.display()
    }

    fn mouse_position(&self) -> Point<Pixels> {
        self.shared.mouse.get()
    }

    fn modifiers(&self) -> Modifiers {
        self.shared.modifiers.get()
    }

    fn capslock(&self) -> Capslock {
        self.shared.capslock.get()
    }

    fn set_input_handler(&mut self, input_handler: PlatformInputHandler) {
        self.inner.set_input_handler(input_handler);
    }

    fn take_input_handler(&mut self) -> Option<PlatformInputHandler> {
        self.inner.take_input_handler()
    }

    fn set_text_input_configuration(&mut self, configuration: gpui::TextInputConfiguration) {
        self.inner.set_text_input_configuration(configuration);
    }

    /// No system alert: GPUI then renders the prompt inside the window.
    fn prompt(
        &self,
        _level: PromptLevel,
        _msg: &str,
        _detail: Option<&str>,
        _answers: &[PromptButton],
    ) -> Option<futures::channel::oneshot::Receiver<usize>> {
        None
    }

    fn activate(&self) {
        activate_later(&self.executor, self.shared.handle.window_id());
    }

    fn is_active(&self) -> bool {
        self.shared.active.get()
    }

    fn is_hovered(&self) -> bool {
        false
    }

    fn background_appearance(&self) -> WindowBackgroundAppearance {
        self.inner.background_appearance()
    }

    fn set_title(&mut self, title: &str) {
        self.inner.set_title(title);
    }

    fn set_background_appearance(&self, background_appearance: WindowBackgroundAppearance) {
        self.inner.set_background_appearance(background_appearance);
    }

    fn minimize(&self) {}

    fn zoom(&self) {}

    fn toggle_fullscreen(&self) {}

    fn is_fullscreen(&self) -> bool {
        self.shared.state.get().fullscreen
    }

    fn frame_waker(&self) -> Option<Rc<dyn Fn()>> {
        let shared = self.shared.clone();
        Some(Rc::new(move || shared.wake()))
    }

    fn on_request_frame(&self, callback: Box<dyn FnMut(RequestFrameOptions)>) {
        self.request_frame.replace(Some(callback));
    }

    /// The operating system's input is not the app's: only injected input reaches it.
    fn on_input(&self, _callback: Box<dyn FnMut(PlatformInput) -> DispatchEventResult>) {}

    fn on_active_status_change(&self, callback: Box<dyn FnMut(bool)>) {
        self.shared.on_active_status_change.replace(Some(callback));
    }

    fn on_hover_status_change(&self, _callback: Box<dyn FnMut(bool)>) {}

    fn on_resize(&self, callback: Box<dyn FnMut(Size<Pixels>, f32)>) {
        self.inner.on_resize(callback);
    }

    fn on_moved(&self, callback: Box<dyn FnMut()>) {
        self.inner.on_moved(callback);
    }

    fn on_should_close(&self, callback: Box<dyn FnMut() -> bool>) {
        self.inner.on_should_close(callback);
    }

    fn on_hit_test_window_control(&self, callback: Box<dyn FnMut() -> Option<WindowControlArea>>) {
        self.inner.on_hit_test_window_control(callback);
    }

    fn on_close(&self, callback: Box<dyn FnOnce()>) {
        self.inner.on_close(callback);
    }

    fn on_appearance_changed(&self, callback: Box<dyn FnMut()>) {
        self.inner.on_appearance_changed(callback);
    }

    fn on_button_layout_changed(&self, callback: Box<dyn FnMut()>) {
        self.inner.on_button_layout_changed(callback);
    }

    /// Never presented: the frame is only captured (`render_to_image`).
    fn draw(&self, _scene: &Scene) {}

    fn schedule_frame(&self) {
        self.shared.wake();
    }

    fn sprite_atlas(&self) -> Arc<dyn PlatformAtlas> {
        self.inner.sprite_atlas()
    }

    fn is_subpixel_rendering_supported(&self) -> bool {
        self.inner.is_subpixel_rendering_supported()
    }

    fn get_title(&self) -> String {
        self.inner.get_title()
    }

    fn set_edited(&mut self, edited: bool) {
        self.inner.set_edited(edited);
    }

    fn set_document_path(&self, path: Option<&Path>) {
        self.inner.set_document_path(path);
    }

    #[cfg(target_os = "macos")]
    fn set_traffic_light_position(&self, position: Point<Pixels>) {
        self.inner.set_traffic_light_position(position);
    }

    #[cfg(target_os = "windows")]
    fn get_raw_handle(&self) -> windows::Win32::Foundation::HWND {
        self.inner.get_raw_handle()
    }

    fn inner_window_bounds(&self) -> WindowBounds {
        self.inner.inner_window_bounds()
    }

    fn request_decorations(&self, decorations: WindowDecorations) {
        self.inner.request_decorations(decorations);
    }

    fn set_input_region(&self, region: Option<&[gpui::Bounds<Pixels>]>) {
        self.inner.set_input_region(region);
    }

    fn window_decorations(&self) -> Decorations {
        self.inner.window_decorations()
    }

    fn set_app_id(&mut self, app_id: &str) {
        self.inner.set_app_id(app_id);
    }

    /// Never mapped (X11): the window exists for the server but is never on screen.
    fn map_window(&mut self) -> anyhow::Result<()> {
        Ok(())
    }

    fn window_controls(&self) -> WindowControls {
        self.inner.window_controls()
    }

    fn set_client_inset(&self, inset: Pixels) {
        self.inner.set_client_inset(inset);
    }

    fn gpu_specs(&self) -> Option<GpuSpecs> {
        self.inner.gpu_specs()
    }

    fn update_ime_position(&self, bounds: gpui::Bounds<Pixels>) {
        self.inner.update_ime_position(bounds);
    }

    fn text_input_state_changed(&self, change: gpui::TextInputStateChange) {
        self.inner.text_input_state_changed(change);
    }

    fn a11y_init(&self, callbacks: gpui::A11yCallbacks) {
        self.inner.a11y_init(callbacks);
    }

    fn a11y_tree_update(&self, tree_update: gpui::accesskit::TreeUpdate) {
        self.inner.a11y_tree_update(tree_update);
    }

    fn a11y_update_window_bounds(&self) {
        self.inner.a11y_update_window_bounds();
    }

    #[cfg(feature = "inspect")]
    fn render_to_image(&self, scene: &Scene) -> anyhow::Result<image::RgbaImage> {
        self.inner.render_to_image(scene)
    }
}
