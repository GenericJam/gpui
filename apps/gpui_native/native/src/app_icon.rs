//! The application identity's icon (`GPUI.Application.Icon`) on the app's native windows.
//!
//! The Elixir side resolves the icon's PNG files (one image, or an asset set of sizes);
//! [`AppIcon::decode`] reads them on the NIF's thread and the GPUI thread installs the
//! result ([`InstalledIcon`]). Each platform takes the image that fits it best:
//!
//! - Windows: every window gets a big (`SM_CXICON`) and a small (`SM_CXSMICON`) icon made
//!   at its DPI (`WM_SETICON`), in place of the executable's icon (`erl.exe` in
//!   development) that GPUI's window class carries. Taskbar, Alt+Tab and title bar show it.
//!   A window that changes DPI (another monitor's scale, or the scale changed) gets the
//!   sizes for its new DPI.
//! - Linux: X11 windows get it as `_NET_WM_ICON`, windows opening through
//!   `WindowOptions::icon` and open ones when the icon is replaced. Wayland has no
//!   per-window icon and takes it from the desktop entry matching the identity's id.
//! - macOS: it becomes the Dock icon (`NSApplication.applicationIconImage`).
//!
//! Headless windows keep the platform default.

use image::{imageops, RgbaImage};
use std::sync::Arc;

/// The X11 `_NET_WM_ICON` size: what docks, task lists and window switchers draw.
#[cfg(target_os = "linux")]
const X11_ICON_SIZE: u32 = 128;

/// Sizes at or below this threshold (in pixels) use the optional small icon
/// (`priv/branding/icon-small.png`) when one is provided.
pub(crate) const SMALL_ICON_MAX_SIZE: u32 = 32;

/// Decoded icon artwork, one image per size the asset set provides, smallest first,
/// plus an optional small icon used for sizes of [`SMALL_ICON_MAX_SIZE`] px and below.
pub(crate) struct AppIcon {
    images: Vec<RgbaImage>,
    small: Option<RgbaImage>,
    /// The largest source PNG as read, for the Dock (AppKit scales it itself).
    #[cfg(target_os = "macos")]
    largest_png: Vec<u8>,
}

impl AppIcon {
    /// Reads and decodes PNG files, plus an optional small icon PNG for sizes of
    /// [`SMALL_ICON_MAX_SIZE`] px and below. Fails naming the first file that is
    /// missing or isn't a PNG it can decode.
    pub(crate) fn decode(paths: &[String], small_path: Option<&str>) -> Result<Self, String> {
        if paths.is_empty() {
            return Err("no icon files".to_string());
        }
        let mut decoded = paths
            .iter()
            .map(|path| read_png(path))
            .collect::<Result<Vec<_>, String>>()?;
        decoded.sort_by_key(|(image, _bytes)| edge(image));

        let small = match small_path {
            Some(path) => Some(read_png(path)?.0),
            None => None,
        };

        #[cfg(target_os = "macos")]
        let largest_png = decoded
            .last()
            .map(|(_image, bytes)| bytes.clone())
            .unwrap_or_default();

        Ok(Self {
            images: decoded.into_iter().map(|(image, _bytes)| image).collect(),
            small,
            #[cfg(target_os = "macos")]
            largest_png,
        })
    }

    /// The artwork as a `size`×`size` image, scaled from the small icon for sizes of
    /// [`SMALL_ICON_MAX_SIZE`] px and below when one is provided, or from the image
    /// that fits best otherwise.
    #[cfg_attr(target_os = "macos", allow(dead_code))]
    pub(crate) fn rendered(&self, size: u32) -> RgbaImage {
        square(source_for(&self.images, self.small.as_ref(), size), size)
    }
}

fn read_png(path: &str) -> Result<(RgbaImage, Vec<u8>), String> {
    let bytes = std::fs::read(path).map_err(|error| format!("{path}: {error}"))?;
    let image = decode_png(&bytes).map_err(|error| format!("{path}: {error}"))?;
    Ok((image, bytes))
}

fn source_for<'a>(
    images: &'a [RgbaImage],
    small: Option<&'a RgbaImage>,
    size: u32,
) -> &'a RgbaImage {
    if size <= SMALL_ICON_MAX_SIZE {
        if let Some(small) = small {
            return small;
        }
    }
    best_fit(images, size)
}

/// Decodes one icon PNG. `mix gpui.icon` checks an image with this too
/// (`check_app_icon`), so an icon it installs is one the app can show.
pub(crate) fn decode_png(bytes: &[u8]) -> Result<RgbaImage, String> {
    let image = image::load_from_memory_with_format(bytes, image::ImageFormat::Png)
        .map_err(|error| error.to_string())?
        .into_rgba8();
    if image.width() == 0 || image.height() == 0 {
        return Err("empty image".to_string());
    }
    Ok(image)
}

/// The size of the icon PNG at `path`, decoded as the app decodes it.
pub(crate) fn check(path: &str) -> Result<(u32, u32), String> {
    let bytes = std::fs::read(path).map_err(|error| error.to_string())?;
    decode_png(&bytes).map(|image| image.dimensions())
}

/// The sizes of the Windows `.ico` (`mix gpui.icon --platforms`): the shell's small, list,
/// large and extra-large icons at 100–200% scale. 256 is stored as a PNG, the rest as
/// 32-bit bitmaps, as Visual Studio writes them; Explorer, rcedit and every icon API
/// read both.
pub(crate) const ICO_SIZES: [u32; 6] = [16, 24, 32, 48, 64, 256];

/// The macOS `.icns` entries, each a PNG: `icp4`–`ic10` are 16–1024 pixels, and
/// `ic11`–`ic14` the Retina (@2x) variants of 16–256 points, as `iconutil` writes them.
pub(crate) const ICNS_ENTRIES: [(&str, u32); 11] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 32),
    ("icp6", 64),
    ("ic12", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic13", 256),
    ("ic09", 512),
    ("ic14", 512),
    ("ic10", 1024),
];

/// The Linux hicolor theme sizes (`hicolor/<N>x<N>/apps/<id>.png`).
pub(crate) const HICOLOR_SIZES: [u32; 7] = [16, 32, 48, 64, 128, 256, 512];

/// The icons a packaged build needs, made from the master icon.
pub(crate) struct PackageIcons {
    /// A Windows `.ico` with an entry for each of [`ICO_SIZES`].
    pub(crate) ico: Vec<u8>,
    /// A macOS `.icns` with the [`ICNS_ENTRIES`].
    pub(crate) icns: Vec<u8>,
    /// A PNG for each of [`HICOLOR_SIZES`].
    pub(crate) hicolor: Vec<(u32, Vec<u8>)>,
}

/// The packaging icons made from the master icon PNG at `path`, optionally using the
/// small icon PNG at `small_path` for sizes of [`SMALL_ICON_MAX_SIZE`] px and below.
/// Decoded as the app decodes them and scaled as the app scales them ([`square`]).
/// Everything is made before anything is returned, so a file that can't be decoded
/// yields only the error.
pub(crate) fn package(path: &str, small_path: Option<&str>) -> Result<PackageIcons, String> {
    let master = read_png(path)?.0;
    let small = match small_path {
        Some(path) => Some(read_png(path)?.0),
        None => None,
    };
    let sizes = ICO_SIZES
        .iter()
        .chain(ICNS_ENTRIES.iter().map(|(_kind, size)| size))
        .chain(HICOLOR_SIZES.iter())
        .copied()
        .collect::<std::collections::BTreeSet<_>>();
    let rendered = sizes
        .into_iter()
        .map(|size| {
            let source = match &small {
                Some(small) if size <= SMALL_ICON_MAX_SIZE => small,
                _ => &master,
            };
            (size, square(source, size))
        })
        .collect::<std::collections::BTreeMap<_, _>>();
    // The `.icns` and hicolor sizes and the large `.ico` one are PNGs, each encoded once.
    let mut pngs = rendered
        .iter()
        .filter(|(size, _image)| {
            ICNS_ENTRIES.iter().any(|(_kind, icns)| icns == *size)
                || HICOLOR_SIZES.contains(size)
                || (ICO_SIZES.contains(size) && !ico_bitmap(**size))
        })
        .map(|(size, image)| Ok((*size, encode_png(image)?)))
        .collect::<Result<std::collections::BTreeMap<_, _>, String>>()?;

    let ico = ico(&ICO_SIZES.map(|size| {
        if ico_bitmap(size) {
            IcoEntry::Bitmap(&rendered[&size])
        } else {
            IcoEntry::Png(size, &pngs[&size])
        }
    }));
    let icns = icns(&ICNS_ENTRIES.map(|(kind, size)| (kind, pngs[&size].as_slice())));
    let hicolor = HICOLOR_SIZES
        .iter()
        .map(|size| {
            (
                *size,
                pngs.remove(size).expect("every hicolor size is a PNG"),
            )
        })
        .collect();
    Ok(PackageIcons { ico, icns, hicolor })
}

/// Whether the `.ico` stores an image of this size as a bitmap: below 256 pixels.
fn ico_bitmap(size: u32) -> bool {
    size < 256
}

fn encode_png(image: &RgbaImage) -> Result<Vec<u8>, String> {
    use image::codecs::png::{CompressionType, FilterType, PngEncoder};
    use image::ImageEncoder;

    let mut png = Vec::new();
    PngEncoder::new_with_quality(&mut png, CompressionType::Best, FilterType::Adaptive)
        .write_image(
            image.as_raw(),
            image.width(),
            image.height(),
            image::ExtendedColorType::Rgba8,
        )
        .map_err(|error| error.to_string())?;
    Ok(png)
}

enum IcoEntry<'a> {
    /// A PNG of `size`×`size` pixels.
    Png(u32, &'a [u8]),
    /// An image stored as a 32-bit bitmap.
    Bitmap(&'a RgbaImage),
}

/// A Windows icon file: the `ICONDIR` header, a 16-byte entry per image (width and height,
/// 0 meaning 256; one plane, 32 bits per pixel; the data's length and offset), then the
/// images' data in the same order.
fn ico(entries: &[IcoEntry]) -> Vec<u8> {
    let data = entries
        .iter()
        .map(|entry| match entry {
            IcoEntry::Png(size, png) => (*size, std::borrow::Cow::Borrowed(*png)),
            IcoEntry::Bitmap(image) => (image.width(), std::borrow::Cow::Owned(dib(image))),
        })
        .collect::<Vec<_>>();
    let header = 6 + 16 * data.len();
    let mut ico =
        Vec::with_capacity(header + data.iter().map(|(_size, bytes)| bytes.len()).sum::<usize>());
    ico.extend(0_u16.to_le_bytes());
    ico.extend(1_u16.to_le_bytes());
    ico.extend((data.len() as u16).to_le_bytes());
    let mut offset = header;
    for (size, bytes) in &data {
        let length = if *size >= 256 { 0 } else { *size as u8 };
        ico.extend([length, length, 0, 0]);
        ico.extend(1_u16.to_le_bytes());
        ico.extend(32_u16.to_le_bytes());
        ico.extend((bytes.len() as u32).to_le_bytes());
        ico.extend((offset as u32).to_le_bytes());
        offset += bytes.len();
    }
    for (_size, bytes) in &data {
        ico.extend_from_slice(bytes);
    }
    ico
}

/// An icon entry's device-independent bitmap: a `BITMAPINFOHEADER` whose height counts the
/// colour rows and the mask's, the 32-bit blue-green-red-alpha rows bottom up, then the
/// 1-bit AND mask (set where the image is fully transparent, for renderers without alpha),
/// its rows padded to 4 bytes.
fn dib(image: &RgbaImage) -> Vec<u8> {
    let (width, height) = image.dimensions();
    let mask_row = width.div_ceil(32) as usize * 4;
    let size = (width * height * 4) as usize + mask_row * height as usize;
    let mut dib = Vec::with_capacity(40 + size);
    dib.extend(40_u32.to_le_bytes());
    dib.extend((width as i32).to_le_bytes());
    dib.extend((2 * height as i32).to_le_bytes());
    dib.extend(1_u16.to_le_bytes());
    dib.extend(32_u16.to_le_bytes());
    dib.extend(0_u32.to_le_bytes()); // BI_RGB
    dib.extend((size as u32).to_le_bytes());
    dib.extend([0; 16]); // resolution and palette: none
    for row in image.rows().rev() {
        for pixel in row {
            let [red, green, blue, alpha] = pixel.0;
            dib.extend([blue, green, red, alpha]);
        }
    }
    for row in image.rows().rev() {
        let mut mask = vec![0_u8; mask_row];
        for (x, pixel) in row.enumerate() {
            if pixel[3] == 0 {
                mask[x / 8] |= 0x80 >> (x % 8);
            }
        }
        dib.extend(mask);
    }
    dib
}

/// An Apple icon image file: `icns` and the file's length, then each entry as its type, its
/// length with this 8-byte header, and its data. Lengths are big-endian.
fn icns(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let length = 8 + entries
        .iter()
        .map(|(_kind, data)| 8 + data.len())
        .sum::<usize>();
    let mut icns = Vec::with_capacity(length);
    icns.extend(b"icns");
    icns.extend((length as u32).to_be_bytes());
    for (kind, data) in entries {
        icns.extend(kind.as_bytes());
        icns.extend(((8 + data.len()) as u32).to_be_bytes());
        icns.extend_from_slice(data);
    }
    icns
}

/// An open window as the platform knows it, for the icon: its `HWND` on Windows, its X11
/// window on Linux (none under Wayland).
#[derive(Clone, Copy)]
pub(crate) enum NativeWindow {
    #[cfg(target_os = "windows")]
    Win32(windows::Win32::Foundation::HWND),
    #[cfg(target_os = "linux")]
    X11(u32),
}

impl NativeWindow {
    #[cfg(any(target_os = "windows", target_os = "linux"))]
    pub(crate) fn of(window: &crate::gpui::Window) -> Option<Self> {
        use raw_window_handle::{HasWindowHandle, RawWindowHandle};

        match HasWindowHandle::window_handle(window).map(|handle| handle.as_raw()) {
            #[cfg(target_os = "windows")]
            Ok(RawWindowHandle::Win32(handle)) => Some(Self::Win32(
                windows::Win32::Foundation::HWND(handle.hwnd.get() as *mut std::ffi::c_void),
            )),
            #[cfg(target_os = "linux")]
            Ok(RawWindowHandle::Xcb(handle)) => Some(Self::X11(handle.window.get())),
            #[cfg(target_os = "linux")]
            Ok(RawWindowHandle::Xlib(handle)) => Some(Self::X11(handle.window as u32)),
            _ => None,
        }
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    pub(crate) fn of(_window: &crate::gpui::Window) -> Option<Self> {
        None
    }
}

/// The installed application icon on the GPUI thread, with the native icons made from it.
pub(crate) struct InstalledIcon {
    #[cfg_attr(not(target_os = "windows"), allow(dead_code))]
    icon: AppIcon,
    #[cfg(target_os = "linux")]
    x11: Arc<RgbaImage>,
    #[cfg(target_os = "linux")]
    x11_data: Vec<u32>,
    /// The big and small icon for each DPI a window has had. They live as long as this
    /// value, so a window never shows an icon that was destroyed.
    #[cfg(target_os = "windows")]
    per_dpi: PerDpi<windows_icon::IconPair>,
}

impl InstalledIcon {
    pub(crate) fn new(icon: AppIcon) -> Self {
        #[cfg(target_os = "linux")]
        let x11 = Arc::new(icon.rendered(X11_ICON_SIZE));
        #[cfg(target_os = "linux")]
        let x11_data = net_wm_icon(&x11, icon.small.as_ref());
        Self {
            #[cfg(target_os = "linux")]
            x11,
            #[cfg(target_os = "linux")]
            x11_data,
            icon,
            #[cfg(target_os = "windows")]
            per_dpi: PerDpi::default(),
        }
    }

    /// Makes this the application's icon (the Dock's on macOS) and every open window's.
    /// On Windows every native icon those windows need is made first: when one can't be,
    /// nothing has changed and the caller keeps the icon it had.
    pub(crate) fn replace_on(&mut self, open: &[NativeWindow]) -> Result<(), String> {
        #[cfg(target_os = "windows")]
        {
            let hwnds = open
                .iter()
                .map(|NativeWindow::Win32(hwnd)| *hwnd)
                .collect::<Vec<_>>();
            let icon = &self.icon;
            self.per_dpi
                .prepare(hwnds.iter().map(|&hwnd| windows_icon::dpi(hwnd)), |dpi| {
                    windows_icon::IconPair::new(icon, dpi)
                })?;
            for hwnd in hwnds {
                self.show_on(NativeWindow::Win32(hwnd));
            }
        }
        #[cfg(target_os = "linux")]
        {
            let windows = open
                .iter()
                .map(|NativeWindow::X11(window)| *window)
                .collect::<Vec<_>>();
            x11_icon::set(&windows, &self.x11_data)?;
        }
        #[cfg(target_os = "macos")]
        {
            let _ = open;
            set_dock_icon(&self.icon)?;
        }
        #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
        let _ = open;
        Ok(())
    }

    /// The image for `WindowOptions::icon`, which only X11 reads.
    pub(crate) fn window_options_icon(&self) -> Option<Arc<RgbaImage>> {
        #[cfg(target_os = "linux")]
        return Some(self.x11.clone());

        #[cfg(not(target_os = "linux"))]
        None
    }

    /// Puts the icon on a window that opened or changed DPI (Windows; elsewhere the
    /// window has it from its options or the app), in the sizes for its current DPI.
    /// Does nothing when the window already shows them.
    pub(crate) fn show_on(&mut self, window: NativeWindow) {
        #[cfg(target_os = "windows")]
        {
            let NativeWindow::Win32(hwnd) = window;
            let dpi = windows_icon::dpi(hwnd);
            let icon = &self.icon;
            if let Err(error) = self
                .per_dpi
                .prepare([dpi], |dpi| windows_icon::IconPair::new(icon, dpi))
            {
                eprintln!("gpui: the application icon was not applied: {error}");
                return;
            }
            if let Some(pair) = self.per_dpi.get(dpi) {
                if !pair.is_on(hwnd) {
                    pair.set_on(hwnd);
                }
            }
        }
        #[cfg(target_os = "linux")]
        if self.icon.small.is_some() {
            let NativeWindow::X11(window) = window;
            if let Err(error) = x11_icon::set(&[window], &self.x11_data) {
                eprintln!("gpui: the application icon was not applied: {error}");
            }
        }
        #[cfg(not(any(target_os = "windows", target_os = "linux")))]
        let _ = window;
    }
}

/// The installed icon, shared by the GPUI thread's command loop and the windows'
/// observers.
pub(crate) type SharedIcon = std::rc::Rc<std::cell::RefCell<Option<InstalledIcon>>>;

/// Puts the installed icon on a window that just opened and, on Windows, again whenever
/// its bounds change to another DPI (a monitor with another scale, or the scale changed):
/// GPUI reports a DPI change as a resize.
pub(crate) fn attach<V: 'static + crate::gpui::Render>(
    handle: &crate::gpui::WindowHandle<V>,
    shared: &SharedIcon,
    cx: &mut crate::gpui::App,
) {
    let shared = shared.clone();
    let _ = handle.update(cx, |_root, window, cx| {
        show(&shared, window);
        #[cfg(target_os = "windows")]
        cx.observe_window_bounds(window, move |_root, window, _cx| show(&shared, window))
            .detach();
        #[cfg(not(target_os = "windows"))]
        let _ = cx;
    });
}

fn show(shared: &SharedIcon, window: &crate::gpui::Window) {
    // Borrowed only while the icon is being replaced, which puts it on every window.
    let Ok(mut installed) = shared.try_borrow_mut() else {
        return;
    };
    if let (Some(installed), Some(native)) = (installed.as_mut(), NativeWindow::of(window)) {
        installed.show_on(native);
    }
}

/// The application icon as one window shows it, for `GPUI.Inspector`'s `windows`.
#[derive(Clone, Debug, Default, PartialEq, rustler::NifMap)]
pub(crate) struct WindowIcon {
    /// Whether the window shows the application icon (macOS: whether the Dock does).
    pub(crate) set: bool,
    /// The sizes in pixels of the images showing an icon: Windows' big and small icon on
    /// the window (whatever set them), X11's `_NET_WM_ICON`, the Dock image's longer edge.
    pub(crate) sizes: Vec<u32>,
}

/// What `window` shows of the installed icon. Wayland windows and headless ones show
/// none: Wayland takes the icon from the desktop entry, headless windows are never seen.
pub(crate) fn on_window(shared: &SharedIcon, window: &crate::gpui::Window) -> WindowIcon {
    let Ok(installed) = shared.try_borrow() else {
        return WindowIcon::default();
    };
    let installed = installed.as_ref();

    #[cfg(target_os = "windows")]
    {
        let Some(NativeWindow::Win32(hwnd)) = NativeWindow::of(window) else {
            return WindowIcon::default();
        };
        let set = installed
            .and_then(|installed| installed.per_dpi.get(windows_icon::dpi(hwnd)))
            .is_some_and(|pair| pair.is_on(hwnd));
        WindowIcon {
            set,
            sizes: windows_icon::shown_sizes(hwnd),
        }
    }
    #[cfg(target_os = "linux")]
    {
        match (installed, NativeWindow::of(window)) {
            (Some(installed), Some(NativeWindow::X11(_window))) => WindowIcon {
                set: true,
                sizes: if installed.icon.small.is_some() {
                    vec![X11_ICON_SIZE, 16, 32]
                } else {
                    vec![X11_ICON_SIZE]
                },
            },
            _ => WindowIcon::default(),
        }
    }
    #[cfg(target_os = "macos")]
    {
        let _ = window;
        installed
            .map(|installed| WindowIcon {
                set: true,
                sizes: if installed.icon.small.is_some() {
                    ICNS_ENTRIES
                        .iter()
                        .map(|(_, size)| *size)
                        .collect::<std::collections::BTreeSet<_>>()
                        .into_iter()
                        .collect()
                } else {
                    installed
                        .icon
                        .images
                        .last()
                        .map(|image| vec![edge(image)])
                        .unwrap_or_default()
                },
            })
            .unwrap_or_default()
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        let _ = (installed, window);
        WindowIcon::default()
    }
}

/// Values made once per DPI, all or nothing for a set of DPIs.
#[cfg(any(target_os = "windows", test))]
struct PerDpi<T> {
    entries: std::collections::HashMap<u32, T>,
}

#[cfg(any(target_os = "windows", test))]
impl<T> Default for PerDpi<T> {
    fn default() -> Self {
        Self {
            entries: std::collections::HashMap::new(),
        }
    }
}

#[cfg(any(target_os = "windows", test))]
impl<T> PerDpi<T> {
    /// Makes the value for every DPI in `dpis` that has none. When one fails nothing is
    /// added and the error is returned.
    fn prepare(
        &mut self,
        dpis: impl IntoIterator<Item = u32>,
        mut make: impl FnMut(u32) -> Result<T, String>,
    ) -> Result<(), String> {
        let mut made = std::collections::HashMap::new();
        for dpi in dpis {
            if !self.entries.contains_key(&dpi) && !made.contains_key(&dpi) {
                made.insert(dpi, make(dpi)?);
            }
        }
        self.entries.extend(made);
        Ok(())
    }

    fn get(&self, dpi: u32) -> Option<&T> {
        self.entries.get(&dpi)
    }
}

/// X11's `_NET_WM_ICON` property: one or more width, height, ARGB image sequences.
/// A window manager can pick the small artwork rather than downscaling the master.
#[cfg(any(target_os = "linux", test))]
fn net_wm_icon(image: &RgbaImage, small: Option<&RgbaImage>) -> Vec<u32> {
    let extra = if small.is_some() {
        4 + 16 * 16 + 32 * 32
    } else {
        0
    };
    let mut data = Vec::with_capacity(2 + image.pixels().len() + extra);
    append_net_wm_icon(&mut data, image);
    if let Some(small) = small {
        for size in [16, 32] {
            append_net_wm_icon(&mut data, &square(small, size));
        }
    }
    data
}

#[cfg(any(target_os = "linux", test))]
fn append_net_wm_icon(data: &mut Vec<u32>, image: &RgbaImage) {
    data.push(image.width());
    data.push(image.height());
    data.extend(image.pixels().map(|pixel| {
        let [red, green, blue, alpha] = pixel.0;
        u32::from_le_bytes([blue, green, red, alpha])
    }));
}

/// Sets `_NET_WM_ICON` on open X11 windows (GPUI only sets it when a window opens),
/// through a connection of its own: a property belongs to the window, not the client.
#[cfg(target_os = "linux")]
mod x11_icon {
    use x11rb::{
        connection::Connection,
        protocol::xproto::{AtomEnum, ConnectionExt, PropMode},
        wrapper::ConnectionExt as _,
    };

    pub(super) fn set(windows: &[u32], icon: &[u32]) -> Result<(), String> {
        if windows.is_empty() {
            return Ok(());
        }
        let error = |error: &dyn std::fmt::Display| format!("X11 window icon: {error}");
        let (connection, _screen) = x11rb::connect(None).map_err(|e| error(&e))?;
        let atom = connection
            .intern_atom(false, b"_NET_WM_ICON")
            .map_err(|e| error(&e))?
            .reply()
            .map_err(|e| error(&e))?
            .atom;
        for &window in windows {
            connection
                .change_property32(PropMode::REPLACE, window, atom, AtomEnum::CARDINAL, icon)
                .map_err(|e| error(&e))?
                .check()
                .map_err(|e| error(&e))?;
        }
        connection.flush().map_err(|e| error(&e))
    }
}

fn edge(image: &RgbaImage) -> u32 {
    image.width().max(image.height())
}

/// The smallest image at least `size` pixels on its longer edge, so it is only ever scaled
/// down; the largest when every image is smaller. `images` is sorted smallest first and
/// not empty.
fn best_fit(images: &[RgbaImage], size: u32) -> &RgbaImage {
    images
        .iter()
        .find(|image| edge(image) >= size)
        .or_else(|| images.last())
        .expect("an icon has at least one image")
}

/// `image` scaled to fit `size`×`size` (Lanczos3, on premultiplied colour so transparent
/// edges don't darken), centred on a transparent square when it isn't square.
fn square(image: &RgbaImage, size: u32) -> RgbaImage {
    if image.width() == size && image.height() == size {
        return image.clone();
    }
    let longer = u64::from(edge(image));
    let fit = |length: u32| {
        ((u64::from(length) * u64::from(size) + longer / 2) / longer).clamp(1, u64::from(size))
            as u32
    };
    let (width, height) = (fit(image.width()), fit(image.height()));

    let mut scaled = premultiplied(image);
    scaled = imageops::resize(&scaled, width, height, imageops::FilterType::Lanczos3);
    unpremultiply(&mut scaled);
    if width == size && height == size {
        return scaled;
    }
    let mut canvas = RgbaImage::new(size, size);
    imageops::overlay(
        &mut canvas,
        &scaled,
        i64::from((size - width) / 2),
        i64::from((size - height) / 2),
    );
    canvas
}

fn premultiplied(image: &RgbaImage) -> RgbaImage {
    let mut image = image.clone();
    for pixel in image.pixels_mut() {
        let alpha = u16::from(pixel[3]);
        for channel in &mut pixel.0[..3] {
            *channel = ((u16::from(*channel) * alpha + 127) / 255) as u8;
        }
    }
    image
}

fn unpremultiply(image: &mut RgbaImage) {
    for pixel in image.pixels_mut() {
        let alpha = u16::from(pixel[3]);
        if alpha == 0 {
            pixel.0 = [0, 0, 0, 0];
            continue;
        }
        for channel in &mut pixel.0[..3] {
            *channel = ((u16::from(*channel) * 255 + alpha / 2) / alpha).min(255) as u8;
        }
    }
}

/// AppKit reads the representation matching the Dock's physical pixel size from ICNS.
/// Encode each pixel size once, including the shared 32px normal/Retina artwork.
#[cfg(any(target_os = "macos", test))]
fn dock_icon_data(icon: &AppIcon) -> Result<Vec<u8>, String> {
    let sizes = ICNS_ENTRIES
        .iter()
        .map(|(_, size)| *size)
        .collect::<std::collections::BTreeSet<_>>();
    let pngs = sizes
        .into_iter()
        .map(|size| Ok((size, encode_png(&icon.rendered(size))?)))
        .collect::<Result<std::collections::BTreeMap<_, _>, String>>()?;
    Ok(icns(
        &ICNS_ENTRIES.map(|(kind, size)| (kind, pngs[&size].as_slice())),
    ))
}

#[cfg(target_os = "macos")]
fn set_dock_icon(icon: &AppIcon) -> Result<(), String> {
    use objc::{class, msg_send, runtime::Object, sel, sel_impl};
    let representations = if icon.small.is_some() {
        Some(dock_icon_data(icon)?)
    } else {
        None
    };
    let bytes = representations.as_deref().unwrap_or(&icon.largest_png);

    unsafe {
        let data: *mut Object =
            msg_send![class!(NSData), dataWithBytes: bytes.as_ptr() length: bytes.len()];
        let image: *mut Object = msg_send![class!(NSImage), alloc];
        let image: *mut Object = msg_send![image, initWithData: data];
        if image.is_null() {
            return Err("AppKit can't read the icon".to_string());
        }
        let app: *mut Object = msg_send![class!(NSApplication), sharedApplication];
        let _: () = msg_send![app, setApplicationIconImage: image];
        let _: () = msg_send![image, release];
    }
    Ok(())
}

#[cfg(target_os = "windows")]
mod windows_icon {
    use super::AppIcon;
    use image::RgbaImage;
    use windows::Win32::{
        Foundation::{HWND, LPARAM, TRUE, WPARAM},
        Graphics::Gdi::{
            CreateBitmap, CreateDIBSection, DeleteObject, GetObjectW, BITMAP, BITMAPINFO,
            BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS,
        },
        UI::{
            HiDpi::{GetDpiForWindow, GetSystemMetricsForDpi},
            WindowsAndMessaging::{
                CreateIconIndirect, DestroyIcon, GetIconInfo, SendMessageW, HICON, ICONINFO,
                ICON_BIG, ICON_SMALL, SM_CXICON, SM_CXSMICON, WM_GETICON, WM_SETICON,
            },
        },
    };

    /// The window's DPI (96 when Windows can't say).
    pub(super) fn dpi(hwnd: HWND) -> u32 {
        match unsafe { GetDpiForWindow(hwnd) } {
            0 => 96,
            dpi => dpi,
        }
    }

    /// The widths of the big and small icon the window has (`WM_GETICON`), each when set.
    pub(super) fn shown_sizes(hwnd: HWND) -> Vec<u32> {
        [ICON_BIG, ICON_SMALL]
            .into_iter()
            .filter_map(|kind| {
                let icon =
                    unsafe { SendMessageW(hwnd, WM_GETICON, Some(WPARAM(kind as usize)), None) };
                if icon.0 == 0 {
                    None
                } else {
                    width(HICON(icon.0 as *mut std::ffi::c_void))
                }
            })
            .collect()
    }

    /// The width of an icon's image in pixels.
    pub(super) fn width(icon: HICON) -> Option<u32> {
        let mut info = ICONINFO::default();
        unsafe { GetIconInfo(icon, &mut info) }.ok()?;
        // SAFETY: BITMAP is plain data; GetObjectW fills it.
        let mut bitmap: BITMAP = unsafe { std::mem::zeroed() };
        // A colour icon's size is its colour bitmap's; a monochrome one's mask holds the
        // image and its mask stacked, so it is as wide as the icon.
        let image = if info.hbmColor.is_invalid() {
            info.hbmMask
        } else {
            info.hbmColor
        };
        let read = unsafe {
            GetObjectW(
                image.into(),
                std::mem::size_of::<BITMAP>() as i32,
                Some((&mut bitmap as *mut BITMAP).cast()),
            )
        };
        unsafe {
            let _ = DeleteObject(info.hbmColor.into());
            let _ = DeleteObject(info.hbmMask.into());
        }
        (read > 0).then_some(bitmap.bmWidth.max(0) as u32)
    }

    /// A window's big and small icon at one DPI. Destroyed when dropped.
    pub(super) struct IconPair {
        big: Icon,
        small: Icon,
    }

    impl IconPair {
        pub(super) fn new(icon: &AppIcon, dpi: u32) -> Result<Self, String> {
            let size = |metric| unsafe { GetSystemMetricsForDpi(metric, dpi) }.max(1) as u32;
            Ok(Self {
                big: Icon::new(&icon.rendered(size(SM_CXICON)))?,
                small: Icon::new(&icon.rendered(size(SM_CXSMICON)))?,
            })
        }

        pub(super) fn set_on(&self, hwnd: HWND) {
            for (kind, icon) in [(ICON_BIG, &self.big), (ICON_SMALL, &self.small)] {
                unsafe {
                    SendMessageW(
                        hwnd,
                        WM_SETICON,
                        Some(WPARAM(kind as usize)),
                        Some(LPARAM(icon.0 .0 as isize)),
                    );
                }
            }
        }

        /// Whether the window shows this pair's big icon already.
        pub(super) fn is_on(&self, hwnd: HWND) -> bool {
            let current =
                unsafe { SendMessageW(hwnd, WM_GETICON, Some(WPARAM(ICON_BIG as usize)), None) };
            current.0 == self.big.0 .0 as isize
        }
    }

    pub(super) struct Icon(pub(super) HICON);

    impl Icon {
        /// A 32-bit icon with alpha from `image`.
        pub(super) fn new(image: &RgbaImage) -> Result<Self, String> {
            let (width, height) = (image.width() as i32, image.height() as i32);
            let info = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: width,
                    // Negative: rows run top-down, as the image's do.
                    biHeight: -height,
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut bits = std::ptr::null_mut();
            let color =
                unsafe { CreateDIBSection(None, &info, DIB_RGB_COLORS, &mut bits, None, 0) }
                    .map_err(|error| format!("CreateDIBSection: {error}"))?;
            let pixels = bgra(image);
            unsafe {
                std::ptr::copy_nonoverlapping(pixels.as_ptr(), bits.cast::<u8>(), pixels.len());
            }
            // With an alpha channel the mask is unused, but an icon needs one.
            let mask = unsafe { CreateBitmap(width, height, 1, 1, None) };
            let icon = unsafe {
                CreateIconIndirect(&ICONINFO {
                    fIcon: TRUE,
                    xHotspot: 0,
                    yHotspot: 0,
                    hbmMask: mask,
                    hbmColor: color,
                })
            };
            unsafe {
                let _ = DeleteObject(color.into());
                let _ = DeleteObject(mask.into());
            }
            icon.map(Self)
                .map_err(|error| format!("CreateIconIndirect: {error}"))
        }
    }

    impl Drop for Icon {
        fn drop(&mut self) {
            let _ = unsafe { DestroyIcon(self.0) };
        }
    }

    /// The image's pixels as an icon's 32-bit colour bitmap holds them: blue, green, red,
    /// alpha (straight, not premultiplied).
    pub(super) fn bgra(image: &RgbaImage) -> Vec<u8> {
        image
            .pixels()
            .flat_map(|pixel| {
                let [red, green, blue, alpha] = pixel.0;
                [blue, green, red, alpha]
            })
            .collect()
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use image::Rgba;

        #[test]
        fn pixels_are_blue_green_red_alpha_with_straight_alpha() {
            let image = RgbaImage::from_fn(2, 1, |x, _y| {
                if x == 0 {
                    Rgba([10, 20, 30, 40])
                } else {
                    Rgba([200, 100, 50, 255])
                }
            });
            assert_eq!(bgra(&image), vec![30, 20, 10, 40, 50, 100, 200, 255]);
        }

        /// The icon's width, height and bits per pixel.
        fn bitmap_of(icon: &Icon) -> (i32, i32, u16) {
            let mut info = ICONINFO::default();
            unsafe { GetIconInfo(icon.0, &mut info) }.expect("icon info");
            let mut bitmap: BITMAP = unsafe { std::mem::zeroed() };
            let read = unsafe {
                GetObjectW(
                    info.hbmColor.into(),
                    std::mem::size_of::<BITMAP>() as i32,
                    Some((&mut bitmap as *mut BITMAP).cast()),
                )
            };
            unsafe {
                let _ = DeleteObject(info.hbmColor.into());
                let _ = DeleteObject(info.hbmMask.into());
            }
            assert!(read > 0);
            (bitmap.bmWidth, bitmap.bmHeight, bitmap.bmBitsPixel)
        }

        #[test]
        fn an_icon_has_the_image_size() {
            let image = RgbaImage::from_pixel(48, 48, Rgba([0, 128, 255, 255]));
            let icon = Icon::new(&image).expect("icon");
            assert_eq!(bitmap_of(&icon), (48, 48, 32));
            assert_eq!(width(icon.0), Some(48));
        }

        #[test]
        fn a_pair_has_the_icon_sizes_of_its_dpi() {
            let icon = AppIcon {
                images: vec![RgbaImage::from_pixel(1024, 1024, Rgba([0, 128, 255, 255]))],
                small: None,
            };
            for dpi in [96, 144, 192] {
                let pair = IconPair::new(&icon, dpi).expect("pair");
                let big = unsafe { GetSystemMetricsForDpi(SM_CXICON, dpi) };
                let small = unsafe { GetSystemMetricsForDpi(SM_CXSMICON, dpi) };
                assert_eq!(bitmap_of(&pair.big), (big, big, 32), "big at {dpi}");
                assert_eq!(bitmap_of(&pair.small), (small, small, 32), "small at {dpi}");
            }
            let at = |dpi| unsafe { GetSystemMetricsForDpi(SM_CXICON, dpi) };
            assert!(at(192) > at(96));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    fn solid(width: u32, height: u32) -> RgbaImage {
        RgbaImage::from_pixel(width, height, Rgba([200, 40, 90, 255]))
    }

    fn set(sizes: &[u32]) -> Vec<RgbaImage> {
        sizes.iter().map(|&size| solid(size, size)).collect()
    }

    #[test]
    fn the_smallest_image_at_least_as_big_is_chosen() {
        let images = set(&[16, 32, 64, 128, 256]);
        assert_eq!(best_fit(&images, 16).width(), 16);
        assert_eq!(best_fit(&images, 20).width(), 32);
        assert_eq!(best_fit(&images, 48).width(), 64);
        assert_eq!(best_fit(&images, 128).width(), 128);
    }

    #[test]
    fn per_dpi_values_are_made_once_per_dpi() {
        let mut cache = PerDpi::default();
        let mut made = Vec::new();
        let mut make = |dpi| {
            made.push(dpi);
            Ok(dpi * 10)
        };
        cache.prepare([96, 144, 96], &mut make).unwrap();
        cache.prepare([144, 192], &mut make).unwrap();
        assert_eq!(made, vec![96, 144, 192]);
        assert_eq!(cache.get(144), Some(&1440));
        assert_eq!(cache.get(120), None);
    }

    #[test]
    fn per_dpi_values_are_all_made_or_none() {
        let mut cache = PerDpi::default();
        cache.prepare([96], Ok).unwrap();
        let error = cache
            .prepare([144, 192], |dpi| {
                if dpi == 192 {
                    Err("no icon at 192".to_string())
                } else {
                    Ok(dpi)
                }
            })
            .unwrap_err();
        assert_eq!(error, "no icon at 192");
        assert_eq!((cache.get(96), cache.get(144)), (Some(&96), None));
    }

    #[test]
    fn the_x11_icon_is_size_then_argb_pixels() {
        let image = RgbaImage::from_fn(2, 1, |x, _y| {
            if x == 0 {
                Rgba([0x11, 0x22, 0x33, 0x44])
            } else {
                Rgba([0xff, 0x00, 0x80, 0xff])
            }
        });
        assert_eq!(
            net_wm_icon(&image, None),
            vec![2, 1, 0x4411_2233, 0xffff_0080]
        );
    }

    #[test]
    fn x11_has_separate_small_representations() {
        let red = Rgba([220, 20, 20, 255]);
        let blue = Rgba([20, 40, 220, 255]);
        let master = RgbaImage::from_pixel(128, 128, red);
        let small = RgbaImage::from_pixel(32, 32, blue);
        let data = net_wm_icon(&master, Some(&small));
        let mut at = 0;
        for (size, color) in [(128, red), (16, blue), (32, blue)] {
            assert_eq!(&data[at..at + 2], &[size, size]);
            at += 2;
            let [r, g, b, a] = color.0;
            let argb = u32::from_le_bytes([b, g, r, a]);
            assert!(data[at..at + (size * size) as usize]
                .iter()
                .all(|p| *p == argb));
            at += (size * size) as usize;
        }
        assert_eq!(at, data.len());
    }

    #[test]
    fn dock_representations_use_physical_pixel_size() {
        let red = Rgba([220, 20, 20, 255]);
        let blue = Rgba([20, 40, 220, 255]);
        let icon = AppIcon {
            images: vec![RgbaImage::from_pixel(256, 256, red)],
            small: Some(RgbaImage::from_pixel(32, 32, blue)),
            #[cfg(target_os = "macos")]
            largest_png: Vec::new(),
        };
        let data = dock_icon_data(&icon).expect("Dock ICNS");
        let mut at = 8;
        for (kind, size) in ICNS_ENTRIES {
            assert_eq!(&data[at..at + 4], kind.as_bytes());
            let length = be32(&data, at + 4) as usize;
            let image = decode_png(&data[at + 8..at + length]).unwrap();
            assert_eq!(image.dimensions(), (size, size));
            let expected = if size <= 32 { blue } else { red };
            assert_eq!(image.get_pixel(size / 2, size / 2), &expected, "{kind}");
            at += length;
        }
        assert_eq!(at, data.len());
    }

    #[test]
    fn the_largest_image_is_chosen_when_all_are_smaller() {
        let images = set(&[16, 32]);
        assert_eq!(best_fit(&images, 48).width(), 32);
    }

    #[test]
    fn rendering_scales_to_the_requested_square() {
        let icon = AppIcon {
            images: set(&[32, 256]),
            small: None,
            #[cfg(target_os = "macos")]
            largest_png: Vec::new(),
        };
        let rendered = icon.rendered(48);
        assert_eq!(rendered.dimensions(), (48, 48));
        assert_eq!(rendered.get_pixel(24, 24), &Rgba([200, 40, 90, 255]));
        assert_eq!(icon.rendered(32).dimensions(), (32, 32));
    }

    #[test]
    fn small_icon_is_used_for_sizes_at_or_below_32() {
        let red = Rgba([220, 20, 20, 255]);
        let blue = Rgba([20, 40, 220, 255]);
        let icon = AppIcon {
            images: vec![RgbaImage::from_pixel(256, 256, red)],
            small: Some(RgbaImage::from_pixel(64, 64, blue)),
            #[cfg(target_os = "macos")]
            largest_png: Vec::new(),
        };
        for size in [16, 20, 24, 32] {
            let rendered = icon.rendered(size);
            assert_eq!(rendered.dimensions(), (size, size));
            assert_eq!(rendered.get_pixel(size / 2, size / 2), &blue, "{size}");
        }
        for size in [33, 40, 48, 64, 128, 256] {
            let rendered = icon.rendered(size);
            assert_eq!(rendered.dimensions(), (size, size));
            assert_eq!(rendered.get_pixel(size / 2, size / 2), &red, "{size}");
        }
    }

    #[test]
    fn a_wide_image_is_centred_on_a_transparent_square() {
        let rendered = square(&solid(64, 32), 32);
        assert_eq!(rendered.dimensions(), (32, 32));
        assert_eq!(rendered.get_pixel(16, 2)[3], 0);
        assert_eq!(rendered.get_pixel(16, 16), &Rgba([200, 40, 90, 255]));
    }

    #[test]
    fn transparent_pixels_do_not_darken_scaled_edges() {
        // Opaque red on the left half, fully transparent black on the right.
        let image = RgbaImage::from_fn(64, 64, |x, _y| {
            if x < 32 {
                Rgba([255, 0, 0, 255])
            } else {
                Rgba([0, 0, 0, 0])
            }
        });
        let rendered = square(&image, 16);
        for x in 0..16 {
            let pixel = rendered.get_pixel(x, 8);
            if pixel[3] > 0 {
                assert!(pixel[0] >= 250, "pixel {x} darkened: {pixel:?}");
            }
        }
    }

    #[test]
    fn decoding_names_a_missing_or_undecodable_file() {
        let dir = std::env::temp_dir().join(format!("gpui-app-icon-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let png = dir.join("icon.png");
        let small = dir.join("icon-small.png");
        let text = dir.join("not.png");
        solid(16, 16).save(&png).unwrap();
        solid(32, 32).save(&small).unwrap();
        std::fs::write(&text, b"not a png").unwrap();
        let path = |path: &std::path::Path| path.to_string_lossy().into_owned();

        let icon = AppIcon::decode(&[path(&png)], None).expect("decodes");
        assert_eq!(icon.images.len(), 1);
        assert!(icon.small.is_none());

        let with_small =
            AppIcon::decode(&[path(&png)], Some(&path(&small))).expect("decodes with small");
        assert!(with_small.small.is_some());

        let error = AppIcon::decode(&[path(&png), path(&text)], None)
            .err()
            .unwrap();
        assert!(error.starts_with(&path(&text)), "{error}");
        let error = AppIcon::decode(&[path(&png)], Some(&path(&text)))
            .err()
            .unwrap();
        assert!(error.starts_with(&path(&text)), "{error}");
        let missing = dir.join("missing.png");
        let error = AppIcon::decode(&[path(&missing)], None).err().unwrap();
        assert!(error.starts_with(&path(&missing)), "{error}");
        let error = AppIcon::decode(&[path(&png)], Some(&path(&missing)))
            .err()
            .unwrap();
        assert!(error.starts_with(&path(&missing)), "{error}");
        assert!(AppIcon::decode(&[], None).is_err());

        std::fs::remove_dir_all(&dir).unwrap();
    }

    // Hand-built PNG files, for the malformed ones no encoder writes.
    fn crc32(bytes: &[u8]) -> u32 {
        let mut crc = 0xffff_ffff_u32;
        for &byte in bytes {
            crc ^= u32::from(byte);
            for _ in 0..8 {
                crc = if crc & 1 == 1 {
                    (crc >> 1) ^ 0xedb8_8320
                } else {
                    crc >> 1
                };
            }
        }
        !crc
    }

    /// `data` as a zlib stream of one stored (uncompressed) block.
    fn zlib_stored(data: &[u8]) -> Vec<u8> {
        let (mut a, mut b) = (1_u32, 0_u32);
        for &byte in data {
            a = (a + u32::from(byte)) % 65_521;
            b = (b + a) % 65_521;
        }
        let length = u16::try_from(data.len()).expect("a small fixture");
        let mut stream = vec![0x78, 0x01, 0x01];
        stream.extend(length.to_le_bytes());
        stream.extend((!length).to_le_bytes());
        stream.extend(data);
        stream.extend(((b << 16) | a).to_be_bytes());
        stream
    }

    fn chunk(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut chunk = (data.len() as u32).to_be_bytes().to_vec();
        chunk.extend(kind);
        chunk.extend(data);
        chunk.extend(crc32(&[&kind[..], data].concat()).to_be_bytes());
        chunk
    }

    /// A 2×2 PNG: `depth`, `color` and `interlace` as IHDR gives them, `rows` the
    /// filtered scanlines (each starting with its filter byte).
    fn png(depth: u8, color: u8, interlace: u8, palette: Option<&[u8]>, rows: &[u8]) -> Vec<u8> {
        let mut header = Vec::new();
        header.extend(2_u32.to_be_bytes());
        header.extend(2_u32.to_be_bytes());
        header.extend([depth, color, 0, 0, interlace]);
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        png.extend(chunk(b"IHDR", &header));
        if let Some(palette) = palette {
            png.extend(chunk(b"PLTE", palette));
        }
        png.extend(chunk(b"IDAT", &zlib_stored(rows)));
        png.extend(chunk(b"IEND", &[]));
        png
    }

    /// Two rows of `bytes_per_row` pixel bytes, each after `filter`.
    fn rows(filter: u8, bytes_per_row: usize) -> Vec<u8> {
        (0..2)
            .flat_map(|_| std::iter::once(filter).chain(std::iter::repeat_n(0x40, bytes_per_row)))
            .collect()
    }

    #[test]
    fn the_decoder_reads_the_png_kinds_icons_come_in() {
        let palette = [255, 0, 0, 0, 0, 255];
        let accepted = [
            ("8-bit RGBA", png(8, 6, 0, None, &rows(0, 8))),
            ("16-bit RGBA", png(16, 6, 0, None, &rows(0, 16))),
            ("indexed", png(8, 3, 0, Some(&palette), &[0, 0, 1, 0, 1, 0])),
            ("grayscale with alpha", png(8, 4, 0, None, &rows(0, 4))),
        ];
        for (kind, bytes) in accepted {
            let image = decode_png(&bytes).unwrap_or_else(|error| panic!("{kind}: {error}"));
            assert_eq!(image.dimensions(), (2, 2), "{kind}");
        }
        let indexed = decode_png(&png(8, 3, 0, Some(&palette), &[0, 0, 1, 0, 1, 0])).unwrap();
        assert_eq!(indexed.get_pixel(1, 0), &Rgba([0, 0, 255, 255]));
    }

    #[test]
    fn the_decoder_refuses_pngs_it_cannot_show() {
        let refused = [
            ("interlaced, no image data", png(8, 6, 1, None, &[])),
            ("bit depth 0", png(0, 6, 0, None, &rows(0, 8))),
            ("unknown row filter", png(8, 6, 0, None, &rows(7, 8))),
            (
                "indexed without a palette",
                png(8, 3, 0, None, &[0, 0, 1, 0, 1, 0]),
            ),
        ];
        for (kind, bytes) in refused {
            assert!(decode_png(&bytes).is_err(), "{kind} decoded");
        }
    }

    fn le16(bytes: &[u8], at: usize) -> u16 {
        u16::from_le_bytes([bytes[at], bytes[at + 1]])
    }

    fn le32(bytes: &[u8], at: usize) -> u32 {
        u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap())
    }

    fn be32(bytes: &[u8], at: usize) -> u32 {
        u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap())
    }

    /// Opaque colour with a fully transparent top-left quarter.
    fn quartered(size: u32) -> RgbaImage {
        RgbaImage::from_fn(size, size, |x, y| {
            if x < size / 4 && y < size / 4 {
                Rgba([0, 0, 0, 0])
            } else {
                Rgba([200, 40, 90, 255])
            }
        })
    }

    /// The packaging icons of a 256×256 master, made once for these tests.
    fn packaged() -> &'static PackageIcons {
        static PACKAGED: std::sync::LazyLock<PackageIcons> = std::sync::LazyLock::new(|| {
            let dir =
                std::env::temp_dir().join(format!("gpui-package-icons-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let master = dir.join("icon.png");
            quartered(256).save(&master).unwrap();
            let icons = package(&master.to_string_lossy(), None).expect("packages");
            std::fs::remove_dir_all(&dir).unwrap();
            icons
        });
        &PACKAGED
    }

    #[test]
    fn the_ico_has_bitmaps_below_256_and_a_png_at_256() {
        let ico = &packaged().ico;
        assert_eq!((le16(ico, 0), le16(ico, 2), le16(ico, 4)), (0, 1, 6));
        let mut end = 6 + 16 * ICO_SIZES.len();
        for (index, &size) in ICO_SIZES.iter().enumerate() {
            let entry = &ico[6 + 16 * index..6 + 16 * (index + 1)];
            let stored = if size == 256 { 0 } else { size as u8 };
            assert_eq!(entry[..4], [stored, stored, 0, 0], "{size}");
            assert_eq!(
                (le16(entry, 4), le16(entry, 6)),
                (1, 32),
                "{size}: planes, bits"
            );
            let (length, offset) = (le32(entry, 8) as usize, le32(entry, 12) as usize);
            assert_eq!(offset, end, "{size}: data follows the previous entry's");
            end += length;
            let data = &ico[offset..offset + length];
            if size == 256 {
                assert_eq!(decode_png(data).unwrap().dimensions(), (256, 256));
            } else {
                let mask_row = size.div_ceil(32) * 4;
                assert_eq!(le32(data, 0), 40, "{size}: BITMAPINFOHEADER");
                assert_eq!((le32(data, 4), le32(data, 8)), (size, 2 * size), "{size}");
                assert_eq!((le16(data, 12), le16(data, 14)), (1, 32), "{size}");
                assert_eq!(
                    length as u32,
                    40 + size * size * 4 + mask_row * size,
                    "{size}"
                );
            }
        }
        assert_eq!(end, ico.len());
        // A reader picks the largest entry.
        let decoded = image::load_from_memory_with_format(ico, image::ImageFormat::Ico).unwrap();
        assert_eq!(decoded.width(), 256);
    }

    #[test]
    fn an_ico_bitmap_reads_back_as_the_image() {
        let image = RgbaImage::from_fn(16, 16, |x, y| match (x < 8, y < 8) {
            (true, true) => Rgba([0, 0, 0, 0]),
            (false, true) => Rgba([255, 0, 0, 255]),
            (true, false) => Rgba([0, 255, 0, 128]),
            (false, false) => Rgba([0, 0, 255, 255]),
        });
        let ico = ico(&[IcoEntry::Bitmap(&image)]);
        let decoded = image::load_from_memory_with_format(&ico, image::ImageFormat::Ico)
            .unwrap()
            .into_rgba8();
        assert_eq!(decoded, image);

        // The AND mask is set where the image is fully transparent; its last row is the
        // image's first (rows run bottom up), each padded to 4 bytes.
        let mask = &ico[ico.len() - 4..];
        assert_eq!(mask, [0xff, 0, 0, 0]);
        let first_mask_row = &ico[ico.len() - 16 * 4..][..4];
        assert_eq!(first_mask_row, [0, 0, 0, 0]);
    }

    #[test]
    fn the_icns_holds_a_png_entry_of_each_type() {
        let icns = &packaged().icns;
        assert_eq!(&icns[..4], b"icns");
        assert_eq!(be32(icns, 4) as usize, icns.len());
        let mut at = 8;
        for (kind, size) in ICNS_ENTRIES {
            assert_eq!(&icns[at..at + 4], kind.as_bytes());
            let length = be32(icns, at + 4) as usize;
            let png = &icns[at + 8..at + length];
            assert_eq!(
                decode_png(png).unwrap().dimensions(),
                (size, size),
                "{kind}"
            );
            at += length;
        }
        assert_eq!(at, icns.len());
    }

    #[test]
    fn hicolor_has_a_scaled_png_per_size() {
        let hicolor = &packaged().hicolor;
        assert_eq!(
            hicolor.iter().map(|(size, _png)| *size).collect::<Vec<_>>(),
            HICOLOR_SIZES
        );
        for (size, png) in hicolor {
            let image = decode_png(png).unwrap();
            assert_eq!(image.dimensions(), (*size, *size));
            assert_eq!(image.get_pixel(0, 0)[3], 0, "{size}: transparent corner");
            assert_eq!(
                image.get_pixel(size - 1, size - 1),
                &Rgba([200, 40, 90, 255]),
                "{size}"
            );
        }
    }

    #[test]
    fn packaging_uses_small_icon_for_sizes_at_or_below_32() {
        let dir = std::env::temp_dir().join(format!("gpui-package-small-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let red = Rgba([220, 20, 20, 255]);
        let blue = Rgba([20, 40, 220, 255]);
        let master = dir.join("icon.png");
        let small = dir.join("icon-small.png");
        RgbaImage::from_pixel(256, 256, red).save(&master).unwrap();
        RgbaImage::from_pixel(64, 64, blue).save(&small).unwrap();

        let icons = package(&master.to_string_lossy(), Some(&small.to_string_lossy()))
            .expect("packages with small");

        // `.ico`: 16, 24, 32 from small (blue); 48, 64, 256 from master (red).
        for (index, &size) in ICO_SIZES.iter().enumerate() {
            let entry = &icons.ico[6 + 16 * index..6 + 16 * (index + 1)];
            let (length, offset) = (le32(entry, 8) as usize, le32(entry, 12) as usize);
            let data = &icons.ico[offset..offset + length];
            let expected = if size <= SMALL_ICON_MAX_SIZE {
                blue
            } else {
                red
            };
            if size == 256 {
                let image = decode_png(data).unwrap();
                assert_eq!(image.get_pixel(128, 128), &expected, "ico {size}");
            } else {
                // First pixel after BITMAPINFOHEADER is BGRA bottom-left.
                assert_eq!(
                    [data[42], data[41], data[40], data[43]],
                    expected.0,
                    "ico {size}"
                );
            }
        }

        // `.icns`: icp4 (16), icp5 (32), ic11 (32) from small (blue); rest from master (red).
        let mut at = 8;
        for (kind, size) in ICNS_ENTRIES {
            let length = be32(&icons.icns, at + 4) as usize;
            let image = decode_png(&icons.icns[at + 8..at + length]).unwrap();
            let expected = if size <= SMALL_ICON_MAX_SIZE {
                blue
            } else {
                red
            };
            assert_eq!(
                image.get_pixel(size / 2, size / 2),
                &expected,
                "icns {kind} ({size})"
            );
            at += length;
        }

        // `hicolor`: 16, 32 from small (blue); 48..512 from master (red).
        for (size, png) in &icons.hicolor {
            let image = decode_png(png).unwrap();
            let expected = if *size <= SMALL_ICON_MAX_SIZE {
                blue
            } else {
                red
            };
            assert_eq!(
                image.get_pixel(size / 2, size / 2),
                &expected,
                "hicolor {size}"
            );
        }

        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn packaging_refuses_a_master_it_cannot_decode() {
        let dir = std::env::temp_dir().join(format!("gpui-package-refused-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let valid = dir.join("valid.png");
        let text = dir.join("icon.png");
        solid(64, 64).save(&valid).unwrap();
        std::fs::write(&text, b"not a png").unwrap();
        assert!(package(&text.to_string_lossy(), None).is_err());
        assert!(package(&dir.join("missing.png").to_string_lossy(), None).is_err());
        assert!(package(&valid.to_string_lossy(), Some(&text.to_string_lossy())).is_err());
        assert!(package(
            &valid.to_string_lossy(),
            Some(&dir.join("missing.png").to_string_lossy())
        )
        .is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
