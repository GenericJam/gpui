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

/// After the display's scale changed: grows `window` to its minimum size at the new scale
/// (`width` × `height` window points) if it is smaller. On macOS the minimum the system
/// enforces while the window is resized becomes it too; elsewhere that stays the one the
/// window opened with until it opens again.
pub(crate) fn fit_minimum_size(window: &mut crate::gpui::Window, width: f32, height: f32) {
    use crate::gpui::{px, size};

    let minimum = size(px(width), px(height));
    set_system_minimum_size(window, width, height);
    let current = window.viewport_size();
    if current.width < minimum.width || current.height < minimum.height {
        window.resize(current.max(&minimum));
    }
}

#[cfg(target_os = "macos")]
fn set_system_minimum_size(window: &crate::gpui::Window, width: f32, height: f32) {
    use objc::{msg_send, runtime::Object, sel, sel_impl};
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    #[repr(C)]
    struct NSSize {
        width: f64,
        height: f64,
    }

    let Ok(RawWindowHandle::AppKit(handle)) =
        HasWindowHandle::window_handle(window).map(|handle| handle.as_raw())
    else {
        return;
    };
    let view = handle.ns_view.as_ptr() as *mut Object;
    unsafe {
        let ns_window: *mut Object = msg_send![view, window];
        if !ns_window.is_null() {
            let minimum = NSSize {
                width: f64::from(width),
                height: f64::from(height),
            };
            let _: () = msg_send![ns_window, setContentMinSize: minimum];
        }
    }
}

#[cfg(not(target_os = "macos"))]
fn set_system_minimum_size(_window: &crate::gpui::Window, _width: f32, _height: f32) {}

#[cfg(test)]
mod tests {
    use super::*;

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

    #[test]
    fn only_finite_positive_scales_are_valid() {
        assert!(valid(1.0) && valid(2.25) && valid(0.5));
        assert!(!valid(0.0) && !valid(-1.0) && !valid(f64::NAN) && !valid(f64::INFINITY));
    }
}
