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

/// A clip at `(x, y)`, `width` × `height`, its corners rounded `radii` (top-left,
/// top-right, bottom-right, bottom-left; each at most half the shorter side).
#[derive(Clone, Copy, Debug)]
struct Shape {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    radii: [f32; 4],
}

impl Shape {
    const SQUARE: Shape = Shape::rounded(0., 0., 100., 100., 20.);

    const fn rounded(x: f32, y: f32, width: f32, height: f32, radius: f32) -> Shape {
        Shape {
            x,
            y,
            width,
            height,
            radii: [radius; 4],
        }
    }

    fn clip(self) -> RoundedClip {
        let [top_left, top_right, bottom_right, bottom_left] = self.radii.map(px);
        RoundedClip::new(
            Bounds::new(
                point(px(self.x), px(self.y)),
                size(px(self.width), px(self.height)),
            ),
            Corners {
                top_left,
                top_right,
                bottom_right,
                bottom_left,
            },
        )
    }

    /// How far `(x, y)` lies outside the shape (negative inside it).
    fn outside(self, x: f32, y: f32) -> f32 {
        let (right, bottom) = (self.x + self.width, self.y + self.height);
        let (left_half, top_half) = (x < self.x + self.width / 2., y < self.y + self.height / 2.);
        let radius = match (left_half, top_half) {
            (true, true) => self.radii[0],
            (false, true) => self.radii[1],
            (false, false) => self.radii[2],
            (true, false) => self.radii[3],
        };
        let (cx, cy) = (
            x.clamp(self.x + radius, right - radius),
            y.clamp(self.y + radius, bottom - radius),
        );
        if (cx, cy) == (x, y) {
            let edges = [x - self.x, y - self.y, right - x, bottom - y];
            return -edges.into_iter().fold(f32::INFINITY, f32::min);
        }
        (x - cx).hypot(y - cy) - radius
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

/// `triangles` cut by each of `shapes` in turn, as nested clips cut a path.
fn cut_to(shapes: &[Shape], triangles: &[[(f32, f32); 3]]) -> Path<Pixels> {
    let mut path = path(triangles);
    for shape in shapes {
        shape.clip().clip_path(&mut path, px(TOLERANCE));
    }
    path
}

fn cut(triangles: &[[(f32, f32); 3]]) -> Path<Pixels> {
    cut_to(&[Shape::SQUARE], triangles)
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

/// Every sample point inside all of `shapes`' rectangles (what their content masks leave)
/// is covered by the path cut by all of them exactly when the uncut path covers it and it
/// lies inside every rounded shape (points within the tolerance of an arc may go either
/// way). The samples are off the half-pixel grid, so none lies on a triangle's side,
/// where floating point decides.
fn assert_cut_to(shapes: &[Shape], triangles: &[[(f32, f32); 3]]) {
    let (uncut, cut) = (path(triangles), cut_to(shapes, triangles));
    let left = shapes.iter().map(|shape| shape.x).fold(f32::MIN, f32::max);
    let top = shapes.iter().map(|shape| shape.y).fold(f32::MIN, f32::max);
    let right = shapes
        .iter()
        .map(|shape| shape.x + shape.width)
        .fold(f32::MAX, f32::min);
    let bottom = shapes
        .iter()
        .map(|shape| shape.y + shape.height)
        .fold(f32::MAX, f32::min);

    let mut inside = 0;
    for step_x in 0..((right - left) * 2.) as usize {
        for step_y in 0..((bottom - top) * 2.) as usize {
            let x = left + step_x as f32 / 2. + 0.237;
            let y = top + step_y as f32 / 2. + 0.261;
            let distance = shapes
                .iter()
                .map(|shape| shape.outside(x, y))
                .fold(f32::MIN, f32::max);
            if shapes
                .iter()
                .any(|shape| shape.outside(x, y).abs() <= TOLERANCE)
            {
                continue;
            }
            let expected = covers(&uncut, (x, y)) && distance < 0.;
            inside += usize::from(expected);
            assert_eq!(
                covers(&cut, (x, y)),
                expected,
                "({x}, {y}), {distance} px outside {shapes:?}, of {triangles:?}"
            );
        }
    }
    assert!(inside > 0, "nothing of {triangles:?} is inside {shapes:?}");
}

#[test]
fn a_path_is_cut_to_the_rounded_shape() {
    let shape = Shape::SQUARE;
    assert_cut_to(&[shape], &shape.fill());
    // A 6 px outline along the clip's edges, as a stroked line is triangles.
    assert_cut_to(
        &[shape],
        &[
            [(-3., -3.), (103., -3.), (103., 3.)],
            [(-3., -3.), (103., 3.), (-3., 3.)],
            [(97., -3.), (103., -3.), (103., 103.)],
            [(97., -3.), (103., 103.), (97., 103.)],
        ],
    );
    // A triangle crossing a corner, its corners given the other way round.
    assert_cut_to(&[shape], &[[(-10., 30.), (40., 40.), (30., -10.)]]);
}

#[test]
fn a_path_is_cut_to_pills_and_circles() {
    // Arcs meeting on the clip's edges (a pill's ends, a circle's quarters).
    for (x, y) in [(0., 0.), (0.3, 0.7), (1000.5, 700.25)] {
        for (width, height) in [(100., 60.), (60., 100.), (60., 60.), (7., 7.)] {
            let shape = Shape::rounded(x, y, width, height, f32::min(width, height) / 2.);
            assert_cut_to(&[shape], &shape.fill());
            // A line across it, wider than the clip.
            assert_cut_to(
                &[shape],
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
fn a_path_is_cut_to_unequal_corners() {
    // Each corner its own radius, one square, two meeting on the left edge.
    let shape = Shape {
        x: 10.,
        y: 5.,
        width: 100.,
        height: 80.,
        radii: [40., 0., 12.5, 40.],
    };
    assert_cut_to(&[shape], &shape.fill());
    assert_cut_to(
        &[shape],
        &[
            [(0., 0.), (120., 40.), (0., 90.)],
            [(60., 0.), (120., 0.), (120., 90.)],
        ],
    );
}

#[test]
fn nested_clips_cut_a_path_to_every_shape() {
    // An inner frame narrower than the outer one, its arcs crossing the outer's, and one
    // inside it with unequal corners.
    let outer = Shape::SQUARE;
    let inner = Shape::rounded(10., 0., 80., 100., 30.);
    let innermost = Shape {
        x: 10.,
        y: 10.,
        width: 80.,
        height: 80.,
        radii: [5., 35., 0., 20.],
    };
    assert_cut_to(&[outer, inner], &outer.fill());
    assert_cut_to(&[outer, inner, innermost], &outer.fill());
    assert_cut_to(
        &[outer, inner, innermost],
        &[[(-10., 30.), (40., 40.), (30., -10.)]],
    );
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
                let shape = Shape::rounded(0., 0., width, 600., radius);
                let nested = Shape::rounded(2., 0., width - 4., 600., radius / 2.);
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

/// A view painting a blue quad and a green path over all of its bounds, counting its
/// paints.
struct Painter {
    paints: std::rc::Rc<std::cell::Cell<usize>>,
}

impl crate::gpui::Render for Painter {
    fn render(
        &mut self,
        _window: &mut crate::gpui::Window,
        _cx: &mut crate::gpui::Context<Self>,
    ) -> impl crate::gpui::IntoElement {
        use crate::gpui::{canvas, fill, rgb, PathBuilder, Styled};

        let paints = self.paints.clone();
        canvas(
            |_, _, _| {},
            move |bounds, _, window, _| {
                paints.set(paints.get() + 1);
                window.paint_quad(fill(bounds, rgb(0x0000ff)));
                let mut path = PathBuilder::fill();
                path.move_to(bounds.origin);
                path.line_to(bounds.top_right());
                path.line_to(bounds.bottom_right());
                path.line_to(bounds.bottom_left());
                path.close();
                window.paint_path(path.build().unwrap(), rgb(0x008000));
            },
        )
        .size_full()
    }
}

/// A 100 × 100 frame at the window's origin rounded `radius`, hiding its overflow, around
/// a cached `Painter`.
struct Frame {
    radius: f32,
    painter: crate::gpui::Entity<Painter>,
}

impl crate::gpui::Render for Frame {
    fn render(
        &mut self,
        _window: &mut crate::gpui::Window,
        _cx: &mut crate::gpui::Context<Self>,
    ) -> impl crate::gpui::IntoElement {
        use crate::gpui::{div, ParentElement, StyleRefinement, Styled};

        div().size_full().child(
            div()
                .w(px(100.))
                .h(px(100.))
                .rounded(px(self.radius))
                .overflow_hidden()
                .child(
                    self.painter
                        .clone()
                        .cached(StyleRefinement::default().size_full()),
                ),
        )
    }
}

mod cached_views {
    use super::*;
    use crate::gpui;
    use crate::gpui::AppContext;

    /// The window's last frame: whether its paths cover `(x, y)` (window points), and its
    /// quads' top-left radii (points).
    fn drawn(cx: &mut gpui::VisualTestContext) -> (impl Fn((f32, f32)) -> bool, Vec<f32>) {
        cx.update(|window, _cx| {
            let scale = window.scale_factor();
            let scene = window.rendered_scene();
            let triangles: Vec<[Point<f32>; 3]> = scene
                .paths
                .iter()
                .flat_map(|path| path.vertices.chunks_exact(3))
                .map(|triangle| {
                    [0, 1, 2].map(|index| {
                        let at = triangle[index].xy_position;
                        point(at.x.0 / scale, at.y.0 / scale)
                    })
                })
                .collect();
            let radii = scene
                .quads
                .iter()
                .map(|quad| quad.corner_radii.top_left.0 / scale)
                .collect();
            let covers = move |(x, y): (f32, f32)| {
                triangles.iter().any(|[a, b, c]| {
                    let side = |p: &Point<f32>, q: &Point<f32>| {
                        (q.x - p.x) * (y - p.y) - (q.y - p.y) * (x - p.x)
                    };
                    let sides = [side(a, b), side(b, c), side(c, a)];
                    sides.iter().all(|side| *side >= 0.) || sides.iter().all(|side| *side <= 0.)
                })
            };
            (covers, radii)
        })
    }

    #[gpui::test]
    fn a_cached_view_follows_the_rounded_clip_around_it(cx: &mut gpui::TestAppContext) {
        let paints = std::rc::Rc::new(std::cell::Cell::new(0));
        let (frame, cx) = cx.add_window_view(|_window, cx| Frame {
            radius: 20.,
            painter: cx.new(|_cx| Painter {
                paints: paints.clone(),
            }),
        });
        let draw = |cx: &mut gpui::VisualTestContext| {
            cx.update(|window, cx| window.draw(cx).clear(cx));
        };

        draw(cx);
        draw(cx);
        // Nothing changed: the second frame reused the first one's paint.
        assert_eq!(paints.get(), 1);
        let (covers, radii) = drawn(cx);
        assert!(!covers((1., 1.)) && covers((8., 8.)) && covers((50., 1.)));
        assert_eq!(radii, [20.]);

        // Only the frame's radius changes; the painter isn't notified.
        for (radius, corner, inside_the_old_arc) in [(0., true, true), (30., false, false)] {
            frame.update(cx, |frame, cx| {
                frame.radius = radius;
                cx.notify();
            });
            draw(cx);
            let (covers, radii) = drawn(cx);
            assert_eq!(covers((1., 1.)), corner, "radius {radius}");
            assert_eq!(covers((8., 8.)), inside_the_old_arc, "radius {radius}");
            assert!(covers((50., 1.)) && covers((50., 50.)));
            assert_eq!(radii, [radius]);
        }
        assert_eq!(paints.get(), 3);
    }
}
