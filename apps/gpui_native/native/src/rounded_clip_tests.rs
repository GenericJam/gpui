//! The patched gpui's rounded overflow clips (`compat/gpui`, `RoundedClip::round` and
//! `RoundedClip::clip_path`): the corner radii a quad or image painted inside a rounded
//! `overflow-hidden` element takes, and the cut of a path painted there.
//! gpui's own unit tests don't build in the patched copy, so these run here.

use crate::gpui::{point, px, size, Bounds, Corners, Path, Pixels, Point, RoundedClip};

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

/// How far outside the clip's arcs a cut path may reach.
const TOLERANCE: f32 = 0.05;

/// A path of `triangles` (corner points), with curve coordinates `(x, y) / 100`.
fn path(triangles: &[[(f32, f32); 3]]) -> Path<Pixels> {
    let mut path = Path::new(point(px(triangles[0][0].0), px(triangles[0][0].1)));
    for triangle in triangles {
        let [a, b, c] = triangle.map(|(x, y)| point(px(x), px(y)));
        let st = |at: Point<Pixels>| point(f32::from(at.x) / 100., f32::from(at.y) / 100.);
        path.push_triangle((a, b, c), (st(a), st(b), st(c)));
    }
    path
}

fn cut(triangles: &[[(f32, f32); 3]]) -> Path<Pixels> {
    let mut path = path(triangles);
    clip().clip_path(&mut path, px(TOLERANCE));
    path
}

/// Whether one of `path`'s triangles covers `(x, y)`.
fn covers(path: &Path<Pixels>, (x, y): (f32, f32)) -> bool {
    path.vertices.chunks_exact(3).any(|triangle| {
        let [a, b, c] = [0, 1, 2].map(|index| triangle[index].xy_position.map(f32::from));
        let side = |p: Point<f32>, q: Point<f32>| (q.x - p.x) * (y - p.y) - (q.y - p.y) * (x - p.x);
        let sides = [side(a, b), side(b, c), side(c, a)];
        sides.iter().all(|side| *side >= 0.) || sides.iter().all(|side| *side <= 0.)
    })
}

/// How far `(x, y)` lies outside the clip's rounded shape (negative inside it).
fn outside(x: f32, y: f32) -> f32 {
    let (cx, cy) = (x.clamp(20., 80.), y.clamp(20., 80.));
    if (cx, cy) == (x, y) {
        return -(x.min(y).min(100. - x).min(100. - y));
    }
    (x - cx).hypot(y - cy) - 20.
}

/// Every sample point of the clip's square is covered by the cut path exactly when the
/// uncut path covers it and it lies inside the rounded shape (points within the
/// tolerance of the arcs may go either way).
fn assert_cut_to_the_shape(triangles: &[[(f32, f32); 3]]) {
    let (uncut, cut) = (path(triangles), cut(triangles));
    for step_x in 0..200 {
        for step_y in 0..200 {
            let (x, y) = (step_x as f32 / 2. + 0.25, step_y as f32 / 2. + 0.25);
            let distance = outside(x, y);
            if distance.abs() <= TOLERANCE {
                continue;
            }
            let expected = covers(&uncut, (x, y)) && distance < 0.;
            assert_eq!(
                covers(&cut, (x, y)),
                expected,
                "({x}, {y}), {distance} px outside the shape, of {triangles:?}"
            );
        }
    }
    for vertex in &cut.vertices {
        let at = vertex.xy_position.map(f32::from);
        assert!(
            outside(at.x, at.y) <= TOLERANCE,
            "{at:?} lies outside the shape"
        );
        let (min, max) = (cut.bounds.origin, cut.bounds.bottom_right());
        let at = vertex.xy_position;
        assert!(min.x <= at.x && at.x <= max.x && min.y <= at.y && at.y <= max.y);
    }
}

#[test]
fn a_path_is_cut_to_the_rounded_shape() {
    // Filling the clip.
    assert_cut_to_the_shape(&[
        [(0., 0.), (100., 0.), (100., 100.)],
        [(0., 0.), (100., 100.), (0., 100.)],
    ]);
    // A 6 px outline along the clip's edges, as a stroked line is triangles.
    assert_cut_to_the_shape(&[
        [(-3., -3.), (103., -3.), (103., 3.)],
        [(-3., -3.), (103., 3.), (-3., 3.)],
        [(97., -3.), (103., -3.), (103., 103.)],
        [(97., -3.), (103., 103.), (97., 103.)],
    ]);
    // A triangle crossing a corner, its corners given the other way round.
    assert_cut_to_the_shape(&[[(-10., 30.), (40., 40.), (30., -10.)]]);
}

#[test]
fn a_path_inside_the_rounded_shape_is_left_alone() {
    let triangles = [
        [(30., 5.), (70., 5.), (50., 95.)],
        [(5., 30.), (12., 30.), (12., 70.)],
    ];
    let (uncut, cut) = (path(&triangles), cut(&triangles));
    let positions = |path: &Path<Pixels>| -> Vec<_> {
        path.vertices
            .iter()
            .map(|vertex| (vertex.xy_position, vertex.st_position))
            .collect()
    };
    assert_eq!(positions(&cut), positions(&uncut));
    assert_eq!(cut.bounds, uncut.bounds);
}

#[test]
fn a_path_outside_the_arcs_is_cut_away() {
    let cut = cut(&[
        [(0., 0.), (4., 0.), (0., 4.)],
        [(100., 100.), (96., 100.), (100., 96.)],
    ]);
    assert!(cut.vertices.is_empty());
}

#[test]
fn the_cut_keeps_the_curve_coordinates_where_they_were() {
    let cut = cut(&[[(-10., 30.), (30., -10.), (40., 40.)]]);
    assert!(cut.vertices.len() > 3);
    for vertex in &cut.vertices {
        let at = vertex.xy_position.map(f32::from);
        let st = vertex.st_position;
        assert!(
            (st.x - at.x / 100.).abs() < 1e-4 && (st.y - at.y / 100.).abs() < 1e-4,
            "{st:?} at {at:?}"
        );
    }
}
