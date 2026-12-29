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

/// Given colours the component theme has no field for as they are drawn here:
/// `UI.data_table` is this crate's own, and so is the keyboard focus ring. None draws the
/// default.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(crate) struct AppColors {
    pub(crate) ring: Option<Hsla>,
    pub(crate) table_head: Option<Hsla>,
    pub(crate) table_head_foreground: Option<Hsla>,
    pub(crate) table_row_border: Option<Hsla>,
    pub(crate) table_selected: Option<Hsla>,
    pub(crate) table_selected_foreground: Option<Hsla>,
}

impl gpui::Global for AppColors {}

impl AppColors {
    pub(crate) fn of(cx: &gpui::App) -> Self {
        cx.try_global::<Self>().copied().unwrap_or_default()
    }
}

/// Makes `mode` the theme, with the `given` colours (name and 0xRRGGBB) over its default
/// ones. An error names the colour at fault and changes nothing.
pub(crate) fn apply(
    mode: ThemeMode,
    given: &[(String, u32)],
    cx: &mut gpui::App,
) -> Result<(), String> {
    let registry = ThemeRegistry::global(cx);
    let default = if mode.is_dark() {
        registry.default_dark_theme()
    } else {
        registry.default_light_theme()
    };
    let (config, app_colors) = if given.is_empty() {
        (default.clone(), AppColors::default())
    } else {
        let (config, app_colors) = configure(default, given)?;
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
    Ok(())
}

fn configure(
    default: &ThemeConfig,
    given: &[(String, u32)],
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
        "overlay" => colors.overlay = Some(translucent(rgb, colors.overlay.as_ref())),
        "scrollbar" => colors.scrollbar = Some(hex),
        "scrollbar_thumb" => colors.scrollbar_thumb = Some(hex),
        "scrollbar_thumb_hover" => colors.scrollbar_thumb_hover = Some(hex),
        "table_head" => app_colors.table_head = color,
        "table_head_foreground" => app_colors.table_head_foreground = color,
        "table_row_border" => app_colors.table_row_border = color,
        "table_selected" => app_colors.table_selected = color,
        "table_selected_foreground" => app_colors.table_selected_foreground = color,
        _ => return Err(format!("unknown theme colour: {name}")),
    }
    Ok(())
}

/// `rgb` as see-through as `default`: an opaque layer behind a dialog would hide the
/// window.
fn translucent(rgb: u32, default: Option<&SharedString>) -> SharedString {
    let alpha = default
        .and_then(|color| gpui_component::try_parse_color(color).ok())
        .map_or(1.0, |color| color.a);
    format!("#{rgb:06x}{:02x}", (alpha * 255.0).round() as u8).into()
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

                apply(mode, &[], cx).unwrap();
                assert_eq!(drawn(cx), default);

                apply(
                    mode,
                    &given(&[("primary", 0x0F766E), ("ring", 0x123456)]),
                    cx,
                )
                .unwrap();
                assert_ne!(drawn(cx), default);

                apply(mode, &[], cx).unwrap();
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
                    cx,
                )
                .unwrap();
                assert_eq!(hex(cx.theme().input), 0x112233);
                assert_eq!(AppColors::of(cx).table_selected.map(hex), Some(0xCCFBF1));

                apply(ThemeMode::Dark, &given(&[("input", 0x445566)]), cx).unwrap();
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
                apply(mode, &red, cx).unwrap();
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
                apply(mode, &[], cx).unwrap();
                let alpha = cx.theme().overlay.a;
                apply(
                    mode,
                    &given(&[
                        ("scrollbar_thumb_hover", 0x00FF00),
                        ("scrollbar_thumb", 0xFF0000),
                        ("overlay", 0x0000FF),
                    ]),
                    cx,
                )
                .unwrap();
                assert_eq!(hex(cx.theme().scrollbar_thumb_hover), 0x00FF00);
                assert_eq!(hex(cx.theme().overlay), 0x0000FF);
                assert!((cx.theme().overlay.a - alpha).abs() < 0.01);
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
                apply(ThemeMode::Dark, &unknown, cx),
                Err("unknown theme colour: primry".to_string())
            );
            let wide = given(&[("primary", 0x1000000)]);
            assert_eq!(
                apply(ThemeMode::Dark, &wide, cx),
                Err("theme colour primary is not in 0..0xFFFFFF: 0x1000000".to_string())
            );
            assert_eq!(drawn(cx), before);
        });
    }
}
