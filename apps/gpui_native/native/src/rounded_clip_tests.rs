//! The patched gpui's rounded overflow clips (`compat/gpui`, `RoundedClip::round`): the
//! corner radii a quad or image painted inside a rounded `overflow-hidden` element takes.
//! gpui's own unit tests don't build in the patched copy, so these run here.

use crate::gpui::{point, px, size, Bounds, Corners, Pixels, RoundedClip};

/// A 100 × 100 clip at the origin with every corner rounded 20 px.
fn clip() -> RoundedClip {
    RoundedClip::new(
        Bounds::new(point(px(0.), px(0.)), size(px(100.), px(100.))),
        Corners::all(px(20.)),
    )
}

fn round(x: f32, y: f32, width: f32, height: f32) -> Corners<Pixels> {
    clip().round(
        Bounds::new(point(px(x), px(y)), size(px(width), px(height))),
        Corners::default(),
    )
}

#[test]
fn a_primitive_inside_the_rounded_shape_keeps_its_corners() {
    // Its top-left corner is 14.1 px from the arc's centre, inside the 20 px radius.
    assert_eq!(round(10., 10., 10., 10.), Corners::default());
    // Beside the straight edges, away from every corner.
    assert_eq!(round(30., 0., 40., 100.), Corners::default());
    // Its own radii stay.
    assert_eq!(
        clip().round(
            Bounds::new(point(px(10.), px(10.)), size(px(10.), px(10.))),
            Corners::all(px(3.)),
        ),
        Corners::all(px(3.))
    );
}

#[test]
fn a_primitive_filling_the_clip_takes_its_radii() {
    assert_eq!(round(0., 0., 100., 100.), Corners::all(px(20.)));
    // Layout rounding within half a pixel counts as filling it.
    assert_eq!(round(-0.25, -0.25, 100.5, 100.5), Corners::all(px(20.)));
    // Only the corners it shares: a top strip rounds its top corners.
    assert_eq!(
        round(0., 0., 100., 40.),
        Corners {
            top_left: px(20.),
            top_right: px(20.),
            bottom_right: px(0.),
            bottom_left: px(0.),
        }
    );
}

#[test]
fn a_corner_poking_past_the_arc_is_rounded_without_cutting_inside_it() {
    for (x, y) in [(2., 2.), (0., 6.), (5., 1.), (1., 12.)] {
        let radius = f32::from(round(x, y, 50., 50.).top_left);
        assert!(radius > 0., "the corner at ({x}, {y}) lies outside the arc");

        // The rounding removes what lies beyond the corner's quarter circle (centre
        // `(x + r, y + r)`); none of the circle may be inside the clip's arc (centre
        // `(20, 20)`, radius 20), and it touches the arc, so the radius is the largest.
        let nearest = (0..=900)
            .map(|step| (step as f32 / 10.).to_radians())
            .map(|angle| {
                let (cx, cy) = (
                    x + radius * (1. - angle.cos()),
                    y + radius * (1. - angle.sin()),
                );
                (20. - cx).hypot(20. - cy)
            })
            .fold(f32::INFINITY, f32::min);
        assert!(
            (nearest - 20.).abs() < 0.01,
            "the corner at ({x}, {y}) with radius {radius} comes {nearest} px from the arc's centre"
        );
    }
}

#[test]
fn a_primitive_sticking_out_of_the_clip_keeps_its_corners() {
    // The content mask cuts its corners off; rounding them would change nothing visible.
    assert_eq!(round(-10., -10., 120., 120.), Corners::default());
}
