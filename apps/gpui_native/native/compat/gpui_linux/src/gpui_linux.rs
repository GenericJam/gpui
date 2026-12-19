#![cfg(any(target_os = "linux", target_os = "freebsd"))]
mod linux;

pub use linux::current_platform;
// GPUI-ELIXIR PATCH: draws an X11 window the server reports fully obscured
// (`gpui_nif`'s `covered.rs`).
#[cfg(feature = "x11")]
pub use linux::draw_if_obscured_x11;
// GPUI-ELIXIR PATCH: the inspector's display scale simulation (`gpui_nif`'s
// `window_state.rs`).
pub use linux::simulate_scale_factor;
