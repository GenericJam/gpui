# gpui_linux (patched copy)

Zed's `crates/gpui_linux` at revision
[`1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a`](https://github.com/zed-industries/zed/tree/1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a/crates/gpui_linux),
the revision `Cargo.lock` pins for every Zed crate. The workspace and `gpui_nif`
manifests substitute it for the git crate with
`[patch."https://github.com/zed-industries/zed"]`. Apache-2.0, as upstream.

It exists so `Window::render_to_image` (GPUI.Inspector screenshots) works on X11 and
Wayland windows, through the patched `gpui_wgpu` beside it. Drop this copy, and its
patch entries, once upstream has an equivalent.

Changes from upstream:

- `Cargo.toml`: workspace inheritance replaced by the values Zed's workspace gave
  (`edition`, `publish`, its `[workspace.lints]`, dependency versions and features;
  Zed crates as `git = "https://github.com/zed-industries/zed"`, the source ID the
  rest of the build uses). `test-support` also enables `gpui_wgpu?/test-support` and
  an optional `image` dependency.
- `src/linux/x11/window.rs`, `src/linux/wayland/window.rs`: `PlatformWindow::render_to_image`
  (feature `test-support`, as on macOS and Windows) calls the window's
  `WgpuRenderer::render_to_image`.
- `src/linux/x11/window.rs`: `PlatformWindow::activate` with no window manager running
  (none lists `_NET_ACTIVE_WINDOW` in the root window's `_NET_SUPPORTED`, as on a bare
  Xvfb) raises the window and gives it the input focus itself, so it becomes active;
  upstream's `_NET_ACTIVE_WINDOW` request went unanswered.
- `LICENSE-APACHE`: a copy of Zed's root `LICENSE-APACHE` in place of upstream's symlink to it.
