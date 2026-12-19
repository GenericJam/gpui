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

/// A clip at `(x, y)`, `width` × `height`, every corner rounded `radius`.
#[derive(Clone, Copy, Debug)]
struct Shape {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radius: f32,
}

impl Shape {
    const SQUARE: Shape = Shape {
        x: 0.,
        y: 0.,
        width: 100.,
        height: 100.,
        radius: 20.,
    };

    fn clip(self) -> RoundedClip {
        RoundedClip::new(
            Bounds::new(
                point(px(self.x), px(self.y)),
                size(px(self.width), px(self.height)),
            ),
            Corners::all(px(self.radius)),
        )
    }

    /// How far `(x, y)` lies outside the shape (negative inside it).
    fn outside(self, x: f32, y: f32) -> f32 {
        let (left, top) = (self.x + self.radius, self.y + self.radius);
        let (right, bottom) = (
            self.x + self.width - self.radius,
            self.y + self.height - self.radius,
        );
        let (cx, cy) = (x.clamp(left, right), y.clamp(top, bottom));
        if (cx, cy) == (x, y) {
            let edges = [
                x - self.x,
                y - self.y,
                self.x + self.width - x,
                self.y + self.height - y,
            ];
            return -edges.into_iter().fold(f32::INFINITY, f32::min);
        }
        (x - cx).hypot(y - cy) - self.radius
    }

    /// Two triangles filling the clip's rectangle.
    fn fill(self) -> Vec<[(f32, f32); 3]> {
        let (left, top) = (self.x, self.y);
        let (right, bottom) = (self.x + self.width, self.y + self.height);
        vec![
            [(left, top), (right, top), (right, bottom)],
            [(left, top), (right, bottom), (left, bottom)],
        ]
    }
}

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

fn cut_to(shape: Shape, triangles: &[[(f32, f32); 3]]) -> Path<Pixels> {
    let mut path = path(triangles);
    shape.clip().clip_path(&mut path, px(TOLERANCE));
    path
}

fn cut(triangles: &[[(f32, f32); 3]]) -> Path<Pixels> {
    cut_to(Shape::SQUARE, triangles)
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

/// Every sample point of the clip's rectangle (what the content mask leaves) is covered
/// by the cut path exactly when the uncut path covers it and it lies inside the rounded
/// shape (points within the tolerance of the arcs may go either way). The samples are
/// off the half-pixel grid, so none lies on a triangle's side, where floating point
/// decides.
fn assert_cut_to(shape: Shape, triangles: &[[(f32, f32); 3]]) {
    let (uncut, cut) = (path(triangles), cut_to(shape, triangles));
    let mut inside = 0;
    for step_x in 0..(shape.width * 2.) as usize {
        for step_y in 0..(shape.height * 2.) as usize {
            let x = shape.x + step_x as f32 / 2. + 0.237;
            let y = shape.y + step_y as f32 / 2. + 0.261;
            let distance = shape.outside(x, y);
            if distance.abs() <= TOLERANCE {
                continue;
            }
            let expected = covers(&uncut, (x, y)) && distance < 0.;
            inside += usize::from(expected);
            assert_eq!(
                covers(&cut, (x, y)),
                expected,
                "({x}, {y}), {distance} px outside {shape:?}, of {triangles:?}"
            );
        }
    }
    assert!(inside > 0, "nothing of {triangles:?} is inside {shape:?}");
}

#[test]
fn a_path_is_cut_to_the_rounded_shape() {
    let shape = Shape::SQUARE;
    assert_cut_to(shape, &shape.fill());
    // A 6 px outline along the clip's edges, as a stroked line is triangles.
    assert_cut_to(
        shape,
        &[
            [(-3., -3.), (103., -3.), (103., 3.)],
            [(-3., -3.), (103., 3.), (-3., 3.)],
            [(97., -3.), (103., -3.), (103., 103.)],
            [(97., -3.), (103., 103.), (97., 103.)],
        ],
    );
    // A triangle crossing a corner, its corners given the other way round.
    assert_cut_to(shape, &[[(-10., 30.), (40., 40.), (30., -10.)]]);
}

#[test]
fn a_path_is_cut_to_pills_and_circles() {
    // Arcs meeting on the clip's edges (a pill's ends, a circle's quarters).
    for (x, y) in [(0., 0.), (0.3, 0.7), (1000.5, 700.25)] {
        for (width, height) in [(100., 60.), (60., 100.), (60., 60.), (7., 7.)] {
            let radius = f32::min(width, height) / 2.;
            let shape = Shape {
                x,
                y,
                width,
                height,
                radius,
            };
            assert_cut_to(shape, &shape.fill());
            // A line across it, wider than the clip.
            assert_cut_to(
                shape,
                &[
                    [
                        (x - 5., y + 2.),
                        (x + width + 5., y + 2.),
                        (x + width + 5., y + 5.),
                    ],
                    [(x - 5., y + 2.), (x + width + 5., y + 5.), (x - 5., y + 5.)],
                ],
            );
        }
    }
}

#[test]
fn a_path_inside_the_rounded_shape_is_left_alone() {
    let triangles = [
        [(30., 5.), (70., 5.), (50., 95.)],
        [(5., 30.), (12., 30.), (12., 70.)],
        // Reaching into a corner's square, not past its arc.
        [(10., 10.), (30., 8.), (30., 30.)],
    ];
    let (uncut, cut) = (path(&triangles), cut(&triangles));
    let positions = |path: &Path<Pixels>| -> Vec<_> {
        path.vertices
            .iter()
            .map(|vertex| (vertex.xy_position, vertex.st_position))
            .collect()
    };
    assert_eq!(positions(&cut), positions(&uncut));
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
fn the_cut_keeps_the_curve_coordinates_and_the_bounds() {
    let triangles = [[(-10., 30.), (30., -10.), (40., 40.)]];
    let (uncut, cut) = (path(&triangles), cut(&triangles));
    assert!(cut.vertices.len() > 3);
    for vertex in &cut.vertices {
        let at = vertex.xy_position.map(f32::from);
        let st = vertex.st_position;
        assert!(
            (st.x - at.x / 100.).abs() < 1e-4 && (st.y - at.y / 100.).abs() < 1e-4,
            "{st:?} at {at:?}"
        );
    }
    // Renderers place a path's gradient in its bounds: a cut path keeps them, so what is
    // left of it keeps its colours.
    assert_eq!(cut.bounds, uncut.bounds);
}

/// The cost of cutting paths: `cargo test --release -p gpui_nif --all-features
/// clip_path_timing -- --ignored --nocapture`.
#[test]
#[ignore = "a timing report, not a check"]
fn clip_path_timing() {
    use std::time::Instant;

    // A strip of `count` thin triangles along the clip's top edge (reaching both top
    // corners) or well inside it.
    let strip = |count: usize, width: f32, y: f32| -> Vec<[(f32, f32); 3]> {
        let step = width / count as f32;
        (0..count)
            .map(|index| {
                let x = index as f32 * step;
                [(x, y), (x + step, y), (x + step / 2., y + 3.)]
            })
            .collect()
    };

    for count in [1_000, 10_000, 100_000] {
        for radius in [16., 64., 256.] {
            for scale in [1., 2.] {
                let width = 600.;
                let shape = Shape {
                    x: 0.,
                    y: 0.,
                    width,
                    height: 600.,
                    radius,
                };
                let nested = Shape {
                    x: 2.,
                    y: 0.,
                    width: width - 4.,
                    height: 600.,
                    radius: radius / 2.,
                };
                for (case, triangles, clips) in [
                    ("edge", strip(count, width, -1.), vec![shape]),
                    ("inside", strip(count, width, 300.), vec![shape]),
                    (
                        "edge, nested",
                        strip(count, width, -1.),
                        vec![shape, nested],
                    ),
                ] {
                    let uncut = path(&triangles);
                    // The best of five, each cutting a fresh copy.
                    let (cutting, cut) = (0..5)
                        .map(|_| {
                            let mut cut = uncut.clone();
                            let started = Instant::now();
                            for clip in &clips {
                                clip.clip().clip_path(&mut cut, px(0.1 / scale));
                            }
                            (started.elapsed(), std::hint::black_box(cut))
                        })
                        .min_by_key(|(elapsed, _)| *elapsed)
                        .unwrap();
                    println!(
                        "{count:>6} triangles, radius {radius:>3}, scale {scale}, {case:<12}: \
                         {cutting:>10.2?}, {} -> {} vertices",
                        uncut.vertices.len(),
                        cut.vertices.len()
                    );
                }
            }
        }
    }
}
