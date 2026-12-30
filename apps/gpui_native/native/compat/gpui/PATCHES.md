# gpui (patched copy)

Zed's `crates/gpui` at revision
[`1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a`](https://github.com/zed-industries/zed/tree/1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a/crates/gpui),
the revision `Cargo.lock` pins for every Zed crate, substituted for the git crate through
`[patch."https://github.com/zed-industries/zed"]`. Apache-2.0, as upstream. `README.md` is
upstream's (the crate's docs include it); these are the patch notes. Re-syncing:
`../README.md`.

It exists for `GPUI.Inspector.clock`: animation time that a test or an agent can pause,
step and finish, so screenshots are stable and animations can be checked frame by frame,
and for keyboard focus fixes `GPUI.Inspector.tab_order` found, so a file drag
`GPUI.Inspector.drop_files` injects always ends, and so `GPUI.Inspector.compose` can
drive an input method's composition.

Changes from upstream (each marked `// GPUI-ELIXIR PATCH:`):

- `src/animation_clock.rs` (new, `gpui::animation_clock`): a process-global clock.
  Running, it is real time minus the time spent paused (one atomic load until anything
  changes it); paused, time stands still and `advance` moves it; finished, time stands
  still and `is_finished()` tells animations to draw their end state. `now()` /
  `now_at(real)` read it; `transition_timer` and `timer` are timers on clock time: each
  races the executor's timer against the next clock change and looks again when either
  comes, so pausing, advancing past the deadline or finishing takes effect at once (the
  first completes at once when finished; the second stands still with the clock);
  `caret()` says whether text carets blink, stay steady or are hidden; `step_frames`
  steps an animated image through every frame whose delay passed.
  `AnimationClock` is the state as a value, unit-tested in `gpui_nif` (`src/clock.rs`).
- `src/gpui.rs`: `pub mod animation_clock`.
- `src/elements/animation.rs`: `AnimationElement` and `SpringAnimationElement` take their
  time from the clock (synced animations through `now_at(executor.now())`). Finished, an
  animation element draws what reduced motion draws (the last animation's end, a
  repeating one's start) and a running spring settles on its target. While time stands
  still, neither requests animation frames.
- `src/elements/img.rs`: animated images step frames on clock time, through every frame
  whose delay passed (`step_frames`: an advance of 350 ms over 100 ms frames moves three
  frames; a redraw without time moving moves none), show their first frame while
  finished, and request no frames while time stands still.
- `src/tab_stop.rs`: a focus handle tracked by two elements in a frame (a wrapper giving
  a control its role and Tab stop, and the control inside tracking the same handle, as
  `UI.input` does) is one tab stop, at the first (outer) element's place and with its
  `tab_stop` flag; later insertions of the handle are ignored. Upstream kept a node for
  each, so `focus_prev` from the inner one moved to the outer one, the same handle:
  Shift+Tab never left the control. Covered by `gpui_native`'s `a11y_test.exs` E2E
  (gpui's own unit tests don't build here: they read fonts the copy leaves out).
- `src/elements/div.rs` (pressed styles, for `GPUI.StateStyle`): an element with only
  `active` / `group_active` styles inserts a hitbox (`should_insert_hitbox` ignored them,
  so no press ever reached it), and a hidden element (`Visibility::Hidden`, painted no
  further) still binds the pressed-state listeners when it has a `group_active` style,
  so `invisible group-active:visible` can show it. The listeners moved, unchanged, from
  `paint_mouse_listeners` into `paint_active_listeners`. Covered by `gpui_native`'s
  `state_styles_test.exs` E2E.
- `src/app.rs`: `App::end_external_paths_drag` ends the active drag of external paths
  (files dragged in from outside the app) when no platform-owned drag is in progress,
  and refreshes the windows. A window that closes while files are dragged over it (its
  drag-enter handler may close it) never receives `FileDropEvent::Exited`, and window
  teardown only ends drags the app started, so the drag outlived it and the next
  `Entered` kept its paths. `gpui_nif` calls it when an injected drag leaves a window
  that is gone (unit-tested there, `src/window.rs`).
- `src/app/entity_map.rs`: the leak detector reports leaked entity handles (by panicking
  as the App drops) only with `GPUI_LEAK_DETECTION=1`. Development builds turn on
  test-support, and with it leak detection, for window capture; since the VM-halt hook
  ends GPUI and drops the App, every exit of such a build panicked otherwise.
- `src/window.rs`: `observe_platform_input(fn(&PlatformInput, &Window))` sets a
  process-global observer that every platform window's input callback calls with the
  event before `Window::dispatch_event`: real pointer, keyboard, scroll and file-drop input
  only, since simulated input calls `dispatch_event` / `dispatch_keystroke` directly.
  `GPUI.Inspector.record_start` turns a person's session into a flow from it (`gpui_nif`'s
  `src/record.rs`, unit-tested there; covered end to end by `gpui_native`'s
  `record_test.exs` E2E).
- `src/app.rs`, `src/window.rs`: `App::simulate_window_appearance(Option<WindowAppearance>)`
  makes `App::window_appearance` and every window's `Window::appearance` report the given
  light/dark appearance instead of the system's (windows opened meanwhile start with it)
  and runs the windows' appearance observers as a change of the system setting does;
  `None` follows the system again (`App::simulated_window_appearance` reads it).
  `GPUI.Inspector.appearance` switches an app between
  light and dark with it, without touching the OS setting (covered by `gpui_native`'s
  `environment_test.exs` E2E). The platform-drawn window chrome keeps the system's look.
- `Cargo.toml`: workspace inheritance replaced by the values Zed's workspace gave
  (`edition`, its `[workspace.lints]`, dependency versions and features; Zed crates as
  `git = "https://github.com/zed-industries/zed"`, the source ID the rest of the build
  uses); examples and dev-dependencies dropped; `publish = false`.
- `LICENSE-APACHE`: a copy of Zed's root `LICENSE-APACHE` in place of upstream's symlink.
- `src/platform/test/window.rs`, `src/app/test_context.rs`: test windows keep the
  accessibility callbacks and the last tree update; `simulate_a11y_activation` connects a
  simulated screen reader, `a11y_tree` returns what the window sent the adapter
  (`GPUI.Test.aria_snapshot/2`), and `simulate_a11y_action` dispatches an
  `accesskit::ActionRequest` through the window's action callback (used by
  `gpui_nif`'s text-input a11y action tests).
- `src/window/a11y.rs`: a focus handle tracked by a wrapper and the control inside it
  focuses the inner node; upstream's second `set_focus` panicked in debug builds.

- `src/styled.rs`, `src/style.rs`, `src/text_system/font_features.rs`:
  `Styled::tabular_nums` and `normal_nums`, for the classes of those names, set the
  inherited `TextStyle::tabular_nums`, which turns the font feature `tnum` on or off among
  the other features when a font is made of the style. Unit-tested in `gpui_nif`
  (`src/numeric_digits_tests.rs`), drawn in `gpui_native`'s `design_options_test.exs` E2E.
- `src/window.rs`: `HitboxBehavior::Cover` with `Window::insert_hitbox_mark`: a hitbox that
  takes the pointer (not the wheel) from the hitboxes between two marks only, unlike
  `BlockMouse` and `BlockMouseExceptScroll`, which take it from the elements around them
  too, and that lets drags through, decided as each event is dispatched. For the scrollbar
  `gpui_nif` draws over content (`src/element/scroll.rs`). Tested in `gpui_native`'s
  `scroll_test.exs` and `gpui_nif`'s `src/element/component/drop_target.rs`.
- `src/text_system/line_wrapper.rs`, `src/text_system/line_layout.rs`: one break rule,
  `LineWrapper::is_wrap_opportunity`, for `wrap_line`, `truncate_wrapped_line` and the
  shaped text `<text>` draws (`LineLayout::compute_wrap_boundaries`). No break before or
  after no-break glue (U+00A0, U+2007, U+202F, U+2011, U+2060, U+FEFF; UAX #14 GL/WJ):
  upstream broke before any non-word character after it, so
  `Documents\u{A0}·\u{A0}ready` left a line starting with `·`. Separators (`·` `•` `‧`
  `∙` `⋅` `–` `—`) never start a line; a line may break after one before a word. CJK
  text breaks between characters as before. `wrap_line` also takes the character that
  overflowed as the next one's predecessor (upstream kept the one before it, so the next
  character's break opportunity was judged wrongly). Unit-tested in `gpui_nif`
  (`src/line_wrap_tests.rs`, on gpui's `NoopTextSystem`).
- `src/window.rs`, `src/elements/div.rs`, `src/view.rs`: rounded overflow clips. Content
  masks are rectangles (every renderer's shaders clip to one), so a div that hides its
  overflow and rounds its corners also pushes a `RoundedClip` (`Window::with_overflow_clip`,
  its inner radii less the border) while its children prepaint and paint; `paint_image`
  and `paint_quad` take extra corner radii from it (`RoundedClip::round`). A corner that
  coincides with the clip's (within half a pixel) gets the clip's radius, so a picture
  or a panel filling a
  `rounded-[8px] overflow-hidden` frame gets its corners. A corner that lies outside the
  clip's arc but further in gets the largest radius that cuts nothing inside the arc
  (`u - sqrt(R² - v²)` for the corner's offsets `u`, `v` from the arc's centre); a corner
  rounding can't follow the clip's circle exactly, so a sliver outside the arc may stay
  visible there, but no content inside the rounded shape is ever cut. A primitive inside
  the rounded shape is untouched. `paint_path` cuts the path's triangles to the clip
  instead (`RoundedClip::clip_path`), on the CPU so every renderer draws the same: a
  triangle reaching past a rounded corner's arc is cut (Sutherland–Hodgman) by the
  sides of a polygon circumscribing that arc, at most a tenth of a device pixel outside
  it, and fanned into triangles again with its curve coordinates interpolated; the
  renderers' path anti-aliasing (MSAA) smooths the cut edges. Each side is a tangent of
  the arc, so it cuts nothing inside the (convex) rounded shape, and the arc's ends are
  exact, so arcs meeting on an edge (pills, circles) leave no sliver of a side; the
  rectangle is the content mask's to cut. Triangles that don't reach a rounded corner,
  or whose corners all lie inside the shape, are kept as they are: a path none of whose
  triangles is cut keeps its mesh (a path reaching no corner costs one bounds check),
  while one with any cut triangle gets a new mesh, the kept triangles copied into it.
  The path keeps its bounds, where renderers place its gradient. A cached view
  (`ViewElement`) keeps the rounded clips around it in its cache key, next to its
  bounds, content mask and text style, so a change of one (an ancestor's radius) paints
  it again instead of replaying primitives cut or rounded for the old one; this is why
  the clip is pushed during prepaint too. `Window::rendered_scene` (test-support) lets
  tests look at the frame drawn last. Text, SVGs and a quad or image extending past the
  clip's edge (more than half a pixel) are still clipped to the rectangle only.
  Deferred draws (overlays) paint after the tree, outside every rounded clip, as they
  paint outside content masks. `RoundedClip` is public so `gpui_nif` can unit-test it
  (`src/rounded_clip_tests.rs`: corner radii, cuts to rounded, pill, circular,
  unequal and nested clips, cached views following an ancestor's radius, and an ignored
  timing report, `clip_path_timing`); covered end to end by `gpui_native`'s
  `rounded_clip_test.exs` E2E.
- `src/assets.rs`, `src/window.rs`: atlas edge texels. Images share atlas textures and
  are sampled with linear filtering, so a scaled image's edge pixels blended in the
  neighbouring tile's texels (a thin fringe of another image's colour). Each image is
  uploaded with its edge pixels repeated one texel around it
  (`RenderImage::atlas_data`; an image at the 16384-texel texture limit gets only the
  room that is left) and `paint_image` paints only the inner tile, so display size and
  UVs are unchanged; an empty frame paints nothing instead of panicking. From
  SteffenDE's fork (df6001a4). Unit-tested in `src/assets.rs`; covered end to end by
  `gpui_native`'s `image_atlas_edge_test.exs` E2E.
- `src/app.rs`, `src/window.rs`: `KeystrokeEvent::is_held`, the key down's
  `KeyDownEvent::is_held` (an auto-repeat of a key held down), for keystroke observers and
  interceptors, so a window shortcut can run once per press (`GPUI.Command`'s `repeat:`).
  `Window::dispatch_key_down(keystroke, is_held, cx)` is `dispatch_keystroke` with the
  key down's `is_held` (`dispatch_keystroke` calls it with `false`): the inspector's
  `press --hold` / `--repeat` and `GPUI.Test.press(ui, key, repeat: n)` send auto-repeats
  through the same path as a typed key. Covered by `gpui_native`'s native
  `command_repeat_test.exs`.
- `src/platform.rs`, `src/window.rs`: input method (IME) composition, simulated and
  observed. `Window::with_input_handler(cx, f)` runs `f` with the input handler of the
  focused element that takes text input (the one the window last drew, which a
  platform's input method edits), from inside an update of the window; `None` when there
  is none. The platform-facing `PlatformInputHandler` methods go through the window's
  async context, which an update of the window has leased, so they can't be used there.
  `GPUI.Inspector.compose` makes its edits with it (`replace_and_mark_text_in_range`,
  `replace_text_in_range`, `unmark_text`; `gpui_nif`'s `src/inspect.rs`, covered by
  `gpui_native`'s `compose_test.exs` E2E). `observe_platform_ime(fn(PlatformImeEdit,
  &Window))` sets a process-global observer that `PlatformInputHandler`'s
  `replace_and_mark_text_in_range` (`Mark`), `replace_text_in_range` while text is marked
  (`Commit`) and `unmark_text` while text is marked (`Unmark`) call before the input
  handles the edit: what macOS, Windows, X11 and Wayland input methods do. The recorder
  takes compositions from it (`gpui_nif`'s `src/record.rs`).

Not routed through the clock: input timing (gesture momentum, the input-rate tracker,
double-click detection) and executor timers in general.
