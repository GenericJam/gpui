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
  (as on a bare Xvfb) raises the window and gives it the input focus itself, so it
  becomes active; upstream's `_NET_ACTIVE_WINDOW` request went unanswered. With one
  running it sends that request, as upstream. `map_window` with no window manager
  likewise gives a newly opened (shown) window the input focus, as a window manager
  gives it to a new window, so it is active and its focus events fire without an
  `activate` (`focus_opened_window`); a window opened with `WindowOptions::focus` false
  (kept as `focus_on_open`) leaves the focus where it is, and headless windows are never
  mapped and never get it. A window manager is running (`window_manager_running`) when
  the root's `_NET_SUPPORTING_WM_CHECK` names a window whose own
  `_NET_SUPPORTING_WM_CHECK` names itself (a live EWMH one; a crashed one leaves a
  property naming a window that is gone), or else when some client has selected the
  root's SubstructureRedirect (any window manager, EWMH or not; the root's
  `all_event_masks`, which this client's selections never add it to). Both are tested
  on an Xvfb of the test's own. Windows also select `KEYMAP_STATE` (see `client.rs`).
- `src/linux/x11/client.rs`: key auto-repeat is reported as `KeyDownEvent::is_held`, as
  on macOS, Windows and Wayland (upstream always said `false` on X11). The client turns
  on XKB's detectable auto-repeat, so the server sends a held key's repeats as presses
  without the release before each, and `held_keys` tracks the keys down: a press of a
  key already down is a repeat; a release, the window losing the keyboard focus, or the
  window with it closing (its FocusOut comes once it is destroyed, and is ignored), forgets
  it. Windows select `KEYMAP_STATE` (`window.rs`), so after each FocusIn the server sends
  a KeymapNotify, in order with the key events, and `held_keys` becomes the keys down
  then: a key held across a focus change stays held, and its next repeat is a repeat,
  not a new press. With an input method (XIM) connected, a key event changes the keys
  down as it is read and forwarded to it (`HeldKeys::forward`), and a press keeps the
  `is_held` it had then when the input method sends it back, so a KeymapNotify read in
  between doesn't make a first press look held. An event sent back never changes the
  keys down; it also accounts for those forwarded before it the input method consumed
  (it answers in order), however many wait, and the rest are forgotten only when the
  input method goes away: one sent back after the window lost the focus keeps its held
  state (a repeat stays a repeat). A server without detectable auto-repeat keeps
  reporting repeats as new presses (logged once at start). `process_x11_events`'
  coalescing of the events read in one go is `KeyEventCoalescer`'s: with detectable
  auto-repeat on (`detectable_auto_repeat`) a release no longer waits to be dropped if a
  press of the same key follows it within 20 ms (`is_auto_repeat_release`, upstream's
  heuristic, kept without it): every release is real, so a quick second press is a
  press, not a held key. Without it, a release waiting is let through before the next
  replaces it (upstream lost the first of two releases in a row, and its key stayed
  held).
- `LICENSE-APACHE`: a copy of Zed's root `LICENSE-APACHE` in place of upstream's symlink to it.
