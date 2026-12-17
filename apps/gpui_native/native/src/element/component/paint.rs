use crate::element::ElementRenderContext;
use crate::{gpui, PaintComponentNode};

pub(crate) fn render_paint(
    node: PaintComponentNode,
    context: &mut ElementRenderContext<'_, '_>,
) -> gpui::AnyElement {
    use gpui::{
        canvas, fill, point, px, Bounds, InteractiveElement, IntoElement, ParentElement,
        PathBuilder, Styled,
    };

    let selector = node.id.clone();
    // Commands are in template points: they grow with the display's UI scale.
    let scale = context.runtime.ui_scale();
    let at = move |value: f64| px(value as f32 * scale);
    let canvas = canvas(
        move |_, _, _| {},
        move |bounds, _, window, _| {
            for command in &node.commands {
                match command.kind.as_str() {
                    "rect" => window.paint_quad(fill(
                        Bounds::new(
                            point(
                                bounds.origin.x + at(command.x),
                                bounds.origin.y + at(command.y),
                            ),
                            gpui::size(at(command.width), at(command.height)),
                        ),
                        gpui::rgba(command.color),
                    )),
                    "line" => {
                        let mut path = PathBuilder::stroke(at(command.width));
                        path.move_to(point(
                            bounds.origin.x + at(command.x),
                            bounds.origin.y + at(command.y),
                        ));
                        path.line_to(point(
                            bounds.origin.x + at(command.x2),
                            bounds.origin.y + at(command.y2),
                        ));
                        if let Ok(path) = path.build() {
                            window.paint_path(path, gpui::rgba(command.color));
                        }
                    }
                    _ => {}
                }
            }
        },
    )
    .size_full();

    crate::element::apply_generated_render_styles(gpui::div(), node.style)
        .debug_selector(|| selector)
        .id(node.id)
        .child(canvas)
        .into_any_element()
}
