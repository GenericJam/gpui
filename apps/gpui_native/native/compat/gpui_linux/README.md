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

- `src/linux.rs`, `src/gpui_linux.rs`, `src/linux/x11/client.rs`, `src/linux/x11/window.rs`,
  `src/linux/wayland/client.rs`, `src/linux/wayland/window.rs`: `simulate_scale_factor`
  (the inspector's `display_scale`, `gpui_nif`'s `window_state.rs`) has the running
  client's windows take another scale factor, or the display's again, as if the display's
  had changed. X11: the client keeps the scale it read from the server
  (`platform_scale_factor`) and reads input at the simulated one; each window keeps its
  place and its content's size in points, asks the server for that size in device pixels
  at the new scale and calls its resize callback with it at once
  (`X11WindowStatePtr::set_scale_factor`), its `WM_NORMAL_HINTS` minimum rescaled before
  that (`rescale_minimum_size`); its renderer follows the `ConfigureNotify`.
  Wayland: the client is remembered in a thread-local (`CLIENT`, as X11's) and a window
  keeps the compositor's scale (`platform_scale`); `rescale` and `simulate_scale` give it
  the simulated scale where it draws through a viewport at a fractional scale (the
  compositor fits any buffer to the viewport), else the compositor's.
- `Cargo.toml`: workspace inheritance replaced by the values Zed's workspace gave
  (`edition`, `publish`, its `[workspace.lints]`, dependency versions and features;
  Zed crates as `git = "https://github.com/zed-industries/zed"`, the source ID the
  rest of the build uses). `test-support` also enables `gpui_wgpu?/test-support` and
  an optional `image` dependency.
- `src/linux/x11/window.rs`, `src/linux/wayland/window.rs`: `PlatformWindow::render_to_image`
  (feature `test-support`, as on macOS and Windows) calls the window's
  `WgpuRenderer::render_to_image`.
- `src/linux/x11/window.rs`: a window opens with its `WM_NORMAL_HINTS` minimum in device
  pixels, rounded up; upstream writes points, too small on a scaled display.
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
- `src/linux/x11/client.rs`, `src/linux/x11.rs`, `src/linux.rs`, `src/gpui_linux.rs`:
  `gpui_linux::draw_if_obscured_x11(x_window)` draws a frame of a mapped window the
  server reports fully obscured (its refresh loop stopped), the frame an Expose would
  draw, and leaves any other window alone; the client remembers itself in a thread-local
  for it. `gpui_nif` calls it while a frame of such a window is waited for
  (`src/covered.rs`), so the inspector reads a covered window (#54). Only a window the
  Composite extension doesn't redirect is ever reported obscured: on a server without
  it (`Xvfb -extension Composite`; GPUI then finds no 32-bit visual), so the E2E suite's
  Xvfb never reports one; `gpui_native`'s `covered_window_test.exs` fails without the
  patch under `xvfb-run -s "-screen 0 1280x1024x24 -extension Composite"`.
- `LICENSE-APACHE`: a copy of Zed's root `LICENSE-APACHE` in place of upstream's symlink to it.
