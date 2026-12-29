//! The colours an application gives the component theme (`theme_colors` of
//! `GPUI.Display.Native`), over gpui-component's default light and dark themes.
//!
//! A given colour goes into the theme's configuration, so gpui-component derives its hover
//! and pressed shades from it. The default themes also name some shades and surfaces
//! outright; those of a given colour are taken out first (`release`), or they would keep
//! the default hue.

use crate::gpui;
use gpui::{Hsla, SharedString};
use gpui_component::{Theme, ThemeConfig, ThemeConfigColors, ThemeMode, ThemeRegistry};
use std::rc::Rc;

/// The selected row of a `UI.data_table` in an application that gives no colour for it.
const TABLE_SELECTED: u32 = 0x1D4ED8;

/// Given colours the component theme has no field for as they are drawn here:
/// `UI.data_table`, the keyboard focus ring and `<scroll>`'s scrollbar are this crate's own.
/// None draws the default.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(crate) struct AppColors {
    pub(crate) ring: Option<Hsla>,
    pub(crate) table_head: Option<Hsla>,
    pub(crate) table_head_foreground: Option<Hsla>,
    pub(crate) table_head_border: Option<Hsla>,
    pub(crate) table_row_border: Option<Hsla>,
    pub(crate) table_selected: Option<Hsla>,
    pub(crate) table_selected_foreground: Option<Hsla>,
    pub(crate) table_selected_border: Option<Hsla>,
    /// Whether the theme's `scrollbar_thumb` is the application's.
    pub(crate) scrollbar_thumb: bool,
}

impl gpui::Global for AppColors {}

impl AppColors {
    pub(crate) fn of(cx: &gpui::App) -> Self {
        cx.try_global::<Self>().copied().unwrap_or_default()
    }

    /// The selected row's background and text. Text the application gives no colour is
    /// white, or near black on a background too light for white.
    pub(crate) fn selected_row(&self) -> (Hsla, Hsla) {
        let background = self
            .table_selected
            .unwrap_or_else(|| gpui::rgb(TABLE_SELECTED).into());
        let foreground = self
            .table_selected_foreground
            .unwrap_or_else(|| readable_on(background));
        (background, foreground)
    }
}

/// White or near black (the light theme's text), whichever contrasts more with
/// `background`, by WCAG's contrast ratio.
fn readable_on(background: Hsla) -> Hsla {
    let dark = Hsla::from(gpui::rgb(0x0A0A0A));
    let contrast = |text: Hsla| {
        let (text, background) = (luminance(text), luminance(background));
        (text.max(background) + 0.05) / (text.min(background) + 0.05)
    };
    if contrast(gpui::white()) >= contrast(dark) {
        gpui::white()
    } else {
        dark
    }
}

fn luminance(color: Hsla) -> f32 {
    let gpui::Rgba { r, g, b, a: _ } = color.into();
    let [r, g, b] = [r, g, b].map(|channel| {
        if channel <= 0.04045 {
            channel / 12.92
        } else {
            ((channel + 0.055) / 1.055).powf(2.4)
        }
    });
    0.2126 * r + 0.7152 * g + 0.0722 * b
}

/// Makes `mode` the theme, with the `given` colours (name and 0xRRGGBB) and overlay
/// opacity over its default ones. An error names the one at fault and changes nothing.
pub(crate) fn apply(
    mode: ThemeMode,
    given: &[(String, u32)],
    overlay_opacity: Option<f64>,
    cx: &mut gpui::App,
) -> Result<(), String> {
    let registry = ThemeRegistry::global(cx);
    let default = if mode.is_dark() {
        registry.default_dark_theme()
    } else {
        registry.default_light_theme()
    };
    let (config, app_colors) = if given.is_empty() && overlay_opacity.is_none() {
        (default.clone(), AppColors::default())
    } else {
        let (config, app_colors) = configure(default, given, overlay_opacity)?;
        (Rc::new(config), app_colors)
    };

    let theme = Theme::global_mut(cx);
    if mode.is_dark() {
        theme.dark_theme = config;
    } else {
        theme.light_theme = config;
    }
    cx.set_global(app_colors);
    Theme::change(mode, None, cx);

    // Without colours of the application's own, the highlighted option of a select keeps
    // the text colour of the others, which is not quite `accent_foreground`.
    let theme = Theme::global_mut(cx);
    let text_given = given.iter().any(|(name, _rgb)| {
        matches!(
            name.as_str(),
            "popover_foreground" | "secondary" | "secondary_foreground"
        )
    });
    theme.option_highlight_foreground = text_given.then_some(theme.accent_foreground);
    // Likewise the search field of a combobox keeps the text colour around it.
    theme.popup_search_foreground = given
        .iter()
        .any(|(name, _rgb)| name == "popover_foreground")
        .then_some(theme.popover_foreground);
    Ok(())
}

fn configure(
    default: &ThemeConfig,
    given: &[(String, u32)],
    overlay_opacity: Option<f64>,
) -> Result<(ThemeConfig, AppColors), String> {
    let mut config = default.clone();
    let mut app_colors = AppColors::default();
    // All of them before any colour is set: a given `scrollbar_thumb_hover` is also a
    // shade of `scrollbar_thumb`.
    for (name, _rgb) in given {
        release(&mut config.colors, name);
    }
    for (name, rgb) in given {
        set(&mut config.colors, &mut app_colors, name, *rgb)?;
    }
    if given
        .iter()
        .any(|(name, _rgb)| name == "secondary" || name == "secondary_foreground")
    {
        // What the pointer is over in a menu, select or sidebar is drawn in the secondary
        // colour, so its text is that colour's.
        config.colors.accent_foreground = config.colors.secondary_foreground.clone();
        config.colors.sidebar_accent_foreground = config.colors.secondary_foreground.clone();
    }
    if let Some(opacity) = overlay_opacity {
        if !(0.0..=1.0).contains(&opacity) {
            return Err(format!(
                "theme overlay_opacity is not in 0.0..1.0: {opacity}"
            ));
        }
        let color = overlay_color(&config.colors);
        config.colors.overlay = Some(hex_with_alpha(color, opacity as f32));
    }
    Ok((config, app_colors))
}

/// Unsets the shades and surfaces that follow the colour `name`, for `apply_config` to
/// derive from it.
fn release(colors: &mut ThemeConfigColors, name: &str) {
    match name {
        "background" => {
            colors.accordion = None;
            colors.sidebar = None;
            colors.status_bar = None;
            colors.tab_active = None;
            colors.title_bar = None;
        }
        "foreground" => {
            colors.sidebar_foreground = None;
            colors.tab_active_foreground = None;
            colors.tab_foreground = None;
        }
        "border" => {
            colors.sidebar_border = None;
            colors.status_bar_border = None;
            colors.title_bar_border = None;
            colors.window_border = None;
        }
        "primary" => {
            colors.primary_active = None;
            colors.primary_hover = None;
        }
        "secondary" => {
            colors.accent = None;
            colors.secondary_active = None;
            colors.secondary_hover = None;
            colors.sidebar_accent = None;
            colors.switch = None;
        }
        "danger" => {
            colors.danger_active = None;
            colors.danger_hover = None;
        }
        "scrollbar_thumb" => colors.scrollbar_thumb_hover = None,
        _ => {}
    }
}

fn set(
    colors: &mut ThemeConfigColors,
    app_colors: &mut AppColors,
    name: &str,
    rgb: u32,
) -> Result<(), String> {
    if rgb > 0xFFFFFF {
        return Err(format!(
            "theme colour {name} is not in 0..0xFFFFFF: {rgb:#X}"
        ));
    }
    let hex = SharedString::from(format!("#{rgb:06x}"));
    let color = Some(Hsla::from(gpui::rgb(rgb)));
    match name {
        "background" => colors.background = Some(hex),
        "foreground" => colors.foreground = Some(hex),
        "border" => colors.border = Some(hex),
        "input" => colors.input = Some(hex),
        "ring" => {
            colors.ring = Some(hex);
            app_colors.ring = color;
        }
        "caret" => colors.caret = Some(hex),
        "selection" => colors.selection = Some(hex),
        "primary" => colors.primary = Some(hex),
        "primary_foreground" => colors.primary_foreground = Some(hex),
        "secondary" => colors.secondary = Some(hex),
        "secondary_foreground" => colors.secondary_foreground = Some(hex),
        "muted" => {
            colors.muted = Some(hex.clone());
            // The bar behind tabs: a muted surface with no name of its own.
            colors.tab_bar = Some(hex.clone());
            colors.tab_bar_segmented = Some(hex);
        }
        "muted_foreground" => colors.muted_foreground = Some(hex),
        "popover" => colors.popover = Some(hex),
        "popover_foreground" => colors.popover_foreground = Some(hex),
        "danger" => colors.danger = Some(hex),
        "danger_foreground" => colors.danger_foreground = Some(hex),
        "progress_bar" => colors.progress_bar = Some(hex),
        "overlay" => {
            // As see-through as the default: an opaque layer behind a dialog would hide the
            // window.
            let alpha = overlay_color(colors).a;
            colors.overlay = Some(hex_with_alpha(gpui::rgb(rgb).into(), alpha));
        }
        "scrollbar" => colors.scrollbar = Some(hex),
        "scrollbar_thumb" => {
            colors.scrollbar_thumb = Some(hex);
            app_colors.scrollbar_thumb = true;
        }
        "scrollbar_thumb_hover" => colors.scrollbar_thumb_hover = Some(hex),
        "table_head" => app_colors.table_head = color,
        "table_head_foreground" => app_colors.table_head_foreground = color,
        "table_head_border" => app_colors.table_head_border = color,
        "table_selected_border" => app_colors.table_selected_border = color,
        "table_row_border" => app_colors.table_row_border = color,
        "table_selected" => app_colors.table_selected = color,
        "table_selected_foreground" => app_colors.table_selected_foreground = color,
        _ => return Err(format!("unknown theme colour: {name}")),
    }
    Ok(())
}

fn overlay_color(colors: &ThemeConfigColors) -> Hsla {
    colors
        .overlay
        .as_ref()
        .and_then(|color| gpui_component::try_parse_color(color).ok())
        .unwrap_or_else(gpui::transparent_black)
}

fn hex_with_alpha(color: Hsla, alpha: f32) -> SharedString {
    let gpui::Rgba { r, g, b, a: _ } = color.into();
    let [r, g, b, a] = [r, g, b, alpha].map(|channel| (channel * 255.0).round() as u8);
    format!("#{r:02x}{g:02x}{b:02x}{a:02x}").into()
}

#[cfg(test)]
mod tests {
    use super::{apply, AppColors};
    use crate::gpui;
    use gpui::Hsla;
    use gpui_component::{ActiveTheme, Theme, ThemeMode};

    fn given(colors: &[(&str, u32)]) -> Vec<(String, u32)> {
        colors
            .iter()
            .map(|(name, rgb)| (name.to_string(), *rgb))
            .collect()
    }

    fn hex(color: Hsla) -> u32 {
        let gpui::Rgba { r, g, b, a: _ } = color.into();
        [r, g, b].iter().fold(0, |rgb, channel| {
            rgb << 8 | (channel * 255.0).round() as u32
        })
    }

    fn drawn(cx: &gpui::App) -> String {
        let theme = cx.theme();
        format!("{:?} {:?} {:?}", theme.mode, theme.colors, theme.tokens)
    }

    #[gpui::test]
    fn no_colours_draw_the_default_themes_also_after_some(cx: &mut gpui::TestAppContext) {
        cx.update(|cx| {
            gpui_component::init(cx);
            for mode in [ThemeMode::Light, ThemeMode::Dark] {
                Theme::change(mode, None, cx);
                let default = drawn(cx);

                // Select options and menu items are drawn in the popover's text colour where
                // gpui-component takes the window's: by default they are the same.
                assert_eq!(cx.theme().popover_foreground, cx.theme().foreground);

                apply(mode, &[], None, cx).unwrap();
                assert_eq!(drawn(cx), default);

                apply(
                    mode,
                    &given(&[("primary", 0x0F766E), ("ring", 0x123456)]),
                    None,
                    cx,
                )
                .unwrap();
                assert_ne!(drawn(cx), default);

                apply(mode, &[], None, cx).unwrap();
                assert_eq!(drawn(cx), default);
                assert_eq!(AppColors::of(cx), AppColors::default());
            }
        });
    }

    #[gpui::test]
    fn each_mode_keeps_its_own_colours_over_switches(cx: &mut gpui::TestAppContext) {
        cx.update(|cx| {
            gpui_component::init(cx);
            for _ in 0..2 {
                apply(
                    ThemeMode::Light,
                    &given(&[("input", 0x112233), ("table_selected", 0xCCFBF1)]),
                    None,
                    cx,
                )
                .unwrap();
                assert_eq!(hex(cx.theme().input), 0x112233);
                assert_eq!(AppColors::of(cx).table_selected.map(hex), Some(0xCCFBF1));

                apply(ThemeMode::Dark, &given(&[("input", 0x445566)]), None, cx).unwrap();
                assert!(cx.theme().is_dark());
                assert_eq!(hex(cx.theme().input), 0x445566);
                assert_eq!(AppColors::of(cx).table_selected, None);
            }
        });
    }

    #[gpui::test]
    fn shades_of_a_given_colour_take_its_hue(cx: &mut gpui::TestAppContext) {
        cx.update(|cx| {
            gpui_component::init(cx);
            // Pure red over the default neutrals: a shade that kept its default is grey.
            let red = given(&[
                ("primary", 0xFF0000),
                ("secondary", 0xFF0000),
                ("danger", 0xFF0000),
                ("scrollbar_thumb", 0xFF0000),
            ]);
            for mode in [ThemeMode::Light, ThemeMode::Dark] {
                apply(mode, &red, None, cx).unwrap();
                let theme = cx.theme();
                for (name, shade) in [
                    ("primary_hover", theme.primary_hover),
                    ("primary_active", theme.primary_active),
                    ("button_primary_hover", theme.button_primary_hover),
                    ("button_primary_active", theme.button_primary_active),
                    ("progress_bar", theme.progress_bar),
                    ("slider_bar", theme.slider_bar),
                    ("secondary_hover", theme.secondary_hover),
                    ("secondary_active", theme.secondary_active),
                    ("accent", theme.accent),
                    ("sidebar_accent", theme.sidebar_accent),
                    ("switch", theme.switch),
                    ("danger_hover", theme.danger_hover),
                    ("danger_active", theme.danger_active),
                    ("button_danger_hover", theme.button_danger_hover),
                    ("scrollbar_thumb_hover", theme.scrollbar_thumb_hover),
                ] {
                    let color = gpui::Rgba::from(shade);
                    assert!(
                        color.r > color.g + 0.3 && color.r > color.b + 0.3,
                        "{name} in {mode:?}: {color:?}"
                    );
                }
            }
        });
    }

    #[gpui::test]
    fn a_given_hover_colour_wins_and_the_overlay_stays_see_through(cx: &mut gpui::TestAppContext) {
        cx.update(|cx| {
            gpui_component::init(cx);
            for mode in [ThemeMode::Light, ThemeMode::Dark] {
                apply(mode, &[], None, cx).unwrap();
                let alpha = cx.theme().overlay.a;
                apply(
                    mode,
                    &given(&[
                        ("scrollbar_thumb_hover", 0x00FF00),
                        ("scrollbar_thumb", 0xFF0000),
                        ("overlay", 0x0000FF),
                    ]),
                    None,
                    cx,
                )
                .unwrap();
                assert_eq!(hex(cx.theme().scrollbar_thumb_hover), 0x00FF00);
                assert_eq!(hex(cx.theme().overlay), 0x0000FF);
                assert!((cx.theme().overlay.a - alpha).abs() < 0.01);
            }
        });
    }

    #[test]
    fn selected_row_text_is_readable_on_the_background_given() {
        let row = |background: Option<u32>, text: Option<u32>| {
            let color = |rgb| Hsla::from(gpui::rgb(rgb));
            let colors = AppColors {
                table_selected: background.map(color),
                table_selected_foreground: text.map(color),
                ..AppColors::default()
            };
            let (background, text) = colors.selected_row();
            (hex(background), hex(text))
        };
        assert_eq!(row(None, None), (0x1D4ED8, 0xFFFFFF));
        assert_eq!(row(Some(0xCCFBF1), None), (0xCCFBF1, 0x0A0A0A));
        assert_eq!(row(Some(0x134E4A), None), (0x134E4A, 0xFFFFFF));
        assert_eq!(row(Some(0xCCFBF1), Some(0x0F766E)), (0xCCFBF1, 0x0F766E));
        assert_eq!(row(None, Some(0xFDE68A)), (0x1D4ED8, 0xFDE68A));
    }

    #[gpui::test]
    fn highlighted_options_and_search_text_change_only_with_colours_for_them(
        cx: &mut gpui::TestAppContext,
    ) {
        cx.update(|cx| {
            gpui_component::init(cx);
            for mode in [ThemeMode::Light, ThemeMode::Dark] {
                for (colors, text) in [
                    (vec![("secondary_foreground", 0xFFFF00)], Some(0xFFFF00)),
                    (vec![("primary", 0xFF0000)], None),
                    (vec![], None),
                ] {
                    apply(mode, &given(&colors), None, cx).unwrap();
                    assert_eq!(cx.theme().option_highlight_foreground.map(hex), text);
                    assert_eq!(cx.theme().popup_search_foreground, None);
                }
                // The default text of the default highlight, not the popover's.
                apply(mode, &given(&[("popover_foreground", 0x00FF00)]), None, cx).unwrap();
                let theme = cx.theme();
                assert_eq!(
                    theme.option_highlight_foreground,
                    Some(theme.accent_foreground)
                );
                assert_eq!(theme.popup_search_foreground.map(hex), Some(0x00FF00));
            }
        });
    }

    #[gpui::test]
    fn the_overlay_takes_the_opacity_given_with_or_without_its_colour(
        cx: &mut gpui::TestAppContext,
    ) {
        cx.update(|cx| {
            gpui_component::init(cx);
            for mode in [ThemeMode::Light, ThemeMode::Dark] {
                apply(mode, &given(&[("overlay", 0x0E131B)]), Some(0.5), cx).unwrap();
                assert_eq!(hex(cx.theme().overlay), 0x0E131B);
                assert!((cx.theme().overlay.a - 0.5).abs() < 0.01);

                apply(mode, &[], Some(0.0), cx).unwrap();
                assert_eq!(cx.theme().overlay.a, 0.0);

                apply(mode, &[], Some(1.0), cx).unwrap();
                assert_eq!(hex(cx.theme().overlay), 0x000000);
                assert_eq!(cx.theme().overlay.a, 1.0);
            }
        });
    }

    #[gpui::test]
    fn a_wrong_colour_is_named_and_changes_nothing(cx: &mut gpui::TestAppContext) {
        cx.update(|cx| {
            gpui_component::init(cx);
            let before = drawn(cx);
            let unknown = given(&[("primary", 0xFF0000), ("primry", 0)]);
            assert_eq!(
                apply(ThemeMode::Dark, &unknown, None, cx),
                Err("unknown theme colour: primry".to_string())
            );
            let wide = given(&[("primary", 0x1000000)]);
            assert_eq!(
                apply(ThemeMode::Dark, &wide, None, cx),
                Err("theme colour primary is not in 0..0xFFFFFF: 0x1000000".to_string())
            );
            assert_eq!(
                apply(ThemeMode::Dark, &[], Some(1.5), cx),
                Err("theme overlay_opacity is not in 0.0..1.0: 1.5".to_string())
            );
            assert_eq!(drawn(cx), before);
        });
    }
}
