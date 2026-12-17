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
