mod dispatcher;
mod headless;
mod keyboard;
mod platform;
mod system_notifications;
#[cfg(any(feature = "wayland", feature = "x11"))]
mod text_system;
#[cfg(feature = "wayland")]
mod wayland;
#[cfg(feature = "x11")]
mod x11;

#[cfg(any(feature = "wayland", feature = "x11"))]
mod xdg_desktop_portal;

pub use dispatcher::*;
pub(crate) use headless::*;
pub(crate) use keyboard::*;
pub(crate) use platform::*;
#[cfg(any(feature = "wayland", feature = "x11"))]
pub(crate) use text_system::*;
#[cfg(feature = "wayland")]
pub(crate) use wayland::*;
#[cfg(feature = "x11")]
pub(crate) use x11::*;
// GPUI-ELIXIR PATCH: see `x11::draw_if_obscured`.
#[cfg(feature = "x11")]
pub use x11::draw_if_obscured as draw_if_obscured_x11;

// GPUI-ELIXIR PATCH: the inspector's display scale simulation (`gpui_nif`'s
// `window_state.rs`): the windows of whichever client runs take `scale` (`None`: the
// display's again) as if the display's had changed. Call it outside any update of the app.
pub fn simulate_scale_factor(scale: Option<f32>) {
    #[cfg(feature = "x11")]
    x11::simulate_x11_scale_factor(scale);
    #[cfg(feature = "wayland")]
    wayland::simulate_wayland_scale_factor(scale);
    #[cfg(not(any(feature = "x11", feature = "wayland")))]
    let _ = scale;
}

use std::rc::Rc;

/// Returns the default platform implementation for the current OS.
pub fn current_platform(headless: bool) -> Rc<dyn gpui::Platform> {
    #[cfg(feature = "x11")]
    use anyhow::Context as _;

    if headless {
        return Rc::new(LinuxPlatform {
            inner: HeadlessClient::new(),
        });
    }

    match gpui::guess_compositor() {
        #[cfg(feature = "wayland")]
        "Wayland" => Rc::new(LinuxPlatform {
            inner: WaylandClient::new(),
        }),

        #[cfg(feature = "x11")]
        "X11" => Rc::new(LinuxPlatform {
            inner: X11Client::new()
                .context("Failed to initialize X11 client.")
                .unwrap(),
        }),

        "Headless" => Rc::new(LinuxPlatform {
            inner: HeadlessClient::new(),
        }),
        _ => unreachable!(
            r#"At least one of the "wayland" or "x11" features must be enabled on gpui_linux or gpui_platform."#
        ),
    }
}
