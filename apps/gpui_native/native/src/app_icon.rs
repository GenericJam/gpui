//! The application identity's icon (`GPUI.Application.Icon`) on the app's native windows.
//!
//! The Elixir side resolves the icon's PNG files (one image, or an asset set of sizes);
//! [`AppIcon::decode`] reads them on the NIF's thread and the GPUI thread installs the
//! result ([`InstalledIcon`]). Each platform takes the image that fits it best:
//!
//! - Windows: every window gets a big (`SM_CXICON`) and a small (`SM_CXSMICON`) icon made
//!   at its DPI (`WM_SETICON`), in place of the executable's icon (`erl.exe` in
//!   development) that GPUI's window class carries. Taskbar, Alt+Tab and title bar show it.
//! - Linux: X11 windows get it as `_NET_WM_ICON` (`WindowOptions::icon`); Wayland has no
//!   per-window icon and takes it from the desktop entry matching the identity's id.
//! - macOS: it becomes the Dock icon (`NSApplication.applicationIconImage`).
//!
//! Headless windows keep the platform default.

use image::{imageops, RgbaImage};
use std::sync::Arc;

/// The X11 `_NET_WM_ICON` size: what docks, task lists and window switchers draw.
#[cfg(any(target_os = "linux", target_os = "freebsd"))]
const X11_ICON_SIZE: u32 = 128;

/// Decoded icon artwork, one image per size the asset set provides, smallest first.
pub(crate) struct AppIcon {
    images: Vec<RgbaImage>,
    /// The largest source PNG as read, for the Dock (AppKit scales it itself).
    #[cfg(target_os = "macos")]
    largest_png: Vec<u8>,
}

impl AppIcon {
    /// Reads and decodes PNG files. Fails naming the first file that is missing or isn't
    /// a PNG it can decode.
    pub(crate) fn decode(paths: &[String]) -> Result<Self, String> {
        if paths.is_empty() {
            return Err("no icon files".to_string());
        }
        let mut decoded = paths
            .iter()
            .map(|path| {
                let bytes = std::fs::read(path).map_err(|error| format!("{path}: {error}"))?;
                let image = image::load_from_memory_with_format(&bytes, image::ImageFormat::Png)
                    .map_err(|error| format!("{path}: {error}"))?
                    .into_rgba8();
                if image.width() == 0 || image.height() == 0 {
                    return Err(format!("{path}: empty image"));
                }
                Ok((image, bytes))
            })
            .collect::<Result<Vec<_>, String>>()?;
        decoded.sort_by_key(|(image, _bytes)| edge(image));

        #[cfg(target_os = "macos")]
        let largest_png = decoded
            .last()
            .map(|(_image, bytes)| bytes.clone())
            .unwrap_or_default();

        Ok(Self {
            images: decoded.into_iter().map(|(image, _bytes)| image).collect(),
            #[cfg(target_os = "macos")]
            largest_png,
        })
    }

    /// The artwork as a `size`×`size` image, scaled from the image that fits best.
    #[cfg_attr(target_os = "macos", allow(dead_code))]
    pub(crate) fn rendered(&self, size: u32) -> RgbaImage {
        square(best_fit(&self.images, size), size)
    }
}

/// The installed application icon on the GPUI thread, with the native icons made from it.
pub(crate) struct InstalledIcon {
    #[cfg_attr(not(target_os = "windows"), allow(dead_code))]
    icon: AppIcon,
    #[cfg(any(target_os = "linux", target_os = "freebsd"))]
    x11: Arc<RgbaImage>,
    #[cfg(target_os = "windows")]
    per_dpi: std::collections::HashMap<u32, windows_icon::IconPair>,
}

impl InstalledIcon {
    /// Makes `icon` the application's icon: the Dock's on macOS, the windows' (see
    /// [`InstalledIcon::apply`] and [`InstalledIcon::window_options_icon`]) elsewhere.
    pub(crate) fn install(icon: AppIcon) -> Self {
        #[cfg(target_os = "macos")]
        set_dock_icon(&icon.largest_png);

        Self {
            #[cfg(any(target_os = "linux", target_os = "freebsd"))]
            x11: Arc::new(icon.rendered(X11_ICON_SIZE)),
            icon,
            #[cfg(target_os = "windows")]
            per_dpi: std::collections::HashMap::new(),
        }
    }

    /// The image for `WindowOptions::icon`, which only X11 reads.
    pub(crate) fn window_options_icon(&self) -> Option<Arc<RgbaImage>> {
        #[cfg(any(target_os = "linux", target_os = "freebsd"))]
        return Some(self.x11.clone());

        #[cfg(not(any(target_os = "linux", target_os = "freebsd")))]
        None
    }

    /// Puts the icon on an open window (Windows; elsewhere the window has it from its
    /// options or the app). The native icons are made once per DPI and live as long as
    /// this value, so a window never shows an icon that was destroyed.
    #[cfg(target_os = "windows")]
    pub(crate) fn apply(&mut self, window: &crate::gpui::Window) {
        use raw_window_handle::{HasWindowHandle, RawWindowHandle};

        let Ok(RawWindowHandle::Win32(handle)) =
            HasWindowHandle::window_handle(window).map(|handle| handle.as_raw())
        else {
            return;
        };
        let hwnd = windows::Win32::Foundation::HWND(handle.hwnd.get() as *mut std::ffi::c_void);
        let dpi = windows_icon::dpi(hwnd);
        let pair = match self.per_dpi.entry(dpi) {
            std::collections::hash_map::Entry::Occupied(entry) => entry.into_mut(),
            std::collections::hash_map::Entry::Vacant(entry) => {
                match windows_icon::IconPair::new(&self.icon, dpi) {
                    Ok(pair) => entry.insert(pair),
                    Err(error) => {
                        eprintln!("gpui: the application icon was not applied: {error}");
                        return;
                    }
                }
            }
        };
        pair.set_on(hwnd);
    }

    #[cfg(not(target_os = "windows"))]
    pub(crate) fn apply(&mut self, _window: &crate::gpui::Window) {}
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

#[cfg(target_os = "macos")]
fn set_dock_icon(png: &[u8]) {
    use objc::{class, msg_send, runtime::Object, sel, sel_impl};

    if png.is_empty() {
        return;
    }
    unsafe {
        let data: *mut Object =
            msg_send![class!(NSData), dataWithBytes: png.as_ptr() length: png.len()];
        let image: *mut Object = msg_send![class!(NSImage), alloc];
        let image: *mut Object = msg_send![image, initWithData: data];
        if image.is_null() {
            eprintln!("gpui: the application icon was not applied: AppKit can't read it");
            return;
        }
        let app: *mut Object = msg_send![class!(NSApplication), sharedApplication];
        let _: () = msg_send![app, setApplicationIconImage: image];
        let _: () = msg_send![image, release];
    }
}

#[cfg(target_os = "windows")]
mod windows_icon {
    use super::AppIcon;
    use image::RgbaImage;
    use windows::Win32::{
        Foundation::{HWND, LPARAM, TRUE, WPARAM},
        Graphics::Gdi::{
            CreateBitmap, CreateDIBSection, DeleteObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB,
            DIB_RGB_COLORS,
        },
        UI::{
            HiDpi::{GetDpiForWindow, GetSystemMetricsForDpi},
            WindowsAndMessaging::{
                CreateIconIndirect, DestroyIcon, SendMessageW, HICON, ICONINFO, ICON_BIG,
                ICON_SMALL, SM_CXICON, SM_CXSMICON, WM_SETICON,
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
        use windows::Win32::{
            Graphics::Gdi::{GetObjectW, BITMAP},
            UI::WindowsAndMessaging::GetIconInfo,
        };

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

        #[test]
        fn an_icon_has_the_image_size() {
            let image = RgbaImage::from_pixel(48, 48, Rgba([0, 128, 255, 255]));
            let icon = Icon::new(&image).expect("icon");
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
            assert_eq!(
                (bitmap.bmWidth, bitmap.bmHeight, bitmap.bmBitsPixel),
                (48, 48, 32)
            );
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
    fn the_largest_image_is_chosen_when_all_are_smaller() {
        let images = set(&[16, 32]);
        assert_eq!(best_fit(&images, 48).width(), 32);
    }

    #[test]
    fn rendering_scales_to_the_requested_square() {
        let icon = AppIcon {
            images: set(&[32, 256]),
            #[cfg(target_os = "macos")]
            largest_png: Vec::new(),
        };
        let rendered = icon.rendered(48);
        assert_eq!(rendered.dimensions(), (48, 48));
        assert_eq!(rendered.get_pixel(24, 24), &Rgba([200, 40, 90, 255]));
        assert_eq!(icon.rendered(32).dimensions(), (32, 32));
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
        let text = dir.join("not.png");
        solid(16, 16).save(&png).unwrap();
        std::fs::write(&text, b"not a png").unwrap();
        let path = |path: &std::path::Path| path.to_string_lossy().into_owned();

        let icon = AppIcon::decode(&[path(&png)]).expect("decodes");
        assert_eq!(icon.images.len(), 1);

        let error = AppIcon::decode(&[path(&png), path(&text)]).err().unwrap();
        assert!(error.starts_with(&path(&text)), "{error}");
        let missing = dir.join("missing.png");
        let error = AppIcon::decode(&[path(&missing)]).err().unwrap();
        assert!(error.starts_with(&path(&missing)), "{error}");
        assert!(AppIcon::decode(&[]).is_err());

        std::fs::remove_dir_all(&dir).unwrap();
    }
}
