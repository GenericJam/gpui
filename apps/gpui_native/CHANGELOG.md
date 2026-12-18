# Changelog

## Unreleased

### Added

- Streamed image resources (`GPUI.Display.Native.open_stream/3`): a pushed frame's
  binary is kept, not copied, until the stream's own decoder thread converts the latest
  one to BGRA (JPEG through zune-jpeg; NV12 and YUY2 as BT.601 limited range) and the
  windows that drew the stream draw again; a window frees the frame image it drew before
  from its texture atlas once its next frame is on screen. Measured headless on an
  Apple M4 Pro, 1280x720 at 30 fps: about 29% of one core for JPEG, 19% for NV12
  and 14% for BGRA (the whole process, rendering included), with steady memory.
- `title` tooltips on native containers: drawn in the window under the element (a
  deferred, window-fitted layer) once the pointer has rested on it or it has had
  keyboard focus for 500 ms of `gpui::animation_clock` time, hidden on leave, press or
  Escape; gpui-component's popover colours (else the window's appearance) at the UI
  scale; an AccessKit `tooltip` node and an inspector record (`tag: "tooltip"`).
- Text runs record `truncated` in the inspector layout when their drawn text is shorter
  than their string; multi-line `UI.input` (gpui-component's auto-grow input with
  `submit_on_enter`) with the `MultilineTextInput` role; the native test op
  `native_test_hover`.
- Real input observation for `GPUI.Inspector.record_start/2`
  (`GPUI.Display.Native.observe_input/2`): presses, releases, wheel turns, keystrokes
  and files dragged in, as the platform delivered them to a visible window, at window
  points with the layout frame they hit; injected input is not observed. The vendored
  gpui gains `observe_platform_input` (compat/gpui/PATCHES.md). System file dialogs a
  person answers are reported through `native_ui(:take_answered)`.
- Each window's frames are timed from its root view's render to the end of its paint,
  the last 4096 kept, and the process's resident memory is read (macOS, Linux, Windows)
  for `GPUI.Inspector.perf/2` (`GPUI.Display.Native.frame_times/3`).
- Crash reports: a native panic, a fatal signal (SIGSEGV, SIGBUS, SIGILL, SIGABRT,
  SIGFPE) or, on Windows, an unhandled exception writes what happened, the thread and a
  backtrace to stderr and to `GPUI_CRASH_DIR` (default `<temp dir>/gpui-crashes`), file
  `gpui-crash-<os pid>-...txt`; the process then dies as it would have. On a fatal
  signal the signal line is written first; its backtrace is best effort (taking it isn't
  signal-safe, so a 5 s watchdog ends the process if it hangs) and the operating
  system's crash report has the authoritative stack. A panic a NIF call recovers from
  (it raises an Elixir error) is no crash: it keeps Rust's one-line message (a backtrace
  with `RUST_BACKTRACE`) and writes no report. Development builds have
  `GPUI.Native.Backend.test_crash/1` to crash on purpose in tests.
- Esc that nothing handles and clicks where nothing takes the focus release keyboard
  focus (unless the window's `release_focus` is off); window-priority shortcuts run
  before a focused control sees their key.
- Radio groups: the keyboard focus follows the check (arrow keys move both; a change the
  app rejects leaves both), Tab enters the group at the checked option (or the first
  enabled one) and leaves it in one press.
- Elements with an `id` (also `UI.input` and `UI.select`) expose it as their
  accessibility id (UI Automation's AutomationId, macOS's AXIdentifier).
- A button, link, heading, tab, checkbox, radio, switch, list or tree item, dialog or
  status without an `accessibility_label` is named by the text inside it, so screen
  readers say "Scan" for `<button>Scan</button>` (before, they got a nameless button).
- Native test sessions read the window's AccessKit tree (`GPUI.Test.aria_snapshot/2`).
  With a screen reader connected, a control whose wrapper and inner element share a focus
  handle (inputs, radio groups) no longer panics debug builds: the inner element is the
  focused node.
- Inspected layouts carry what the accessibility checks need (`GPUI.Inspector.a11y_audit/2`,
  `tab_order/2`): a text run's color, font size and weight in force, a container's or
  text run's own background (a solid color, or `[]` for a gradient or pattern), whether
  anything in the window has keyboard focus (`focus`), and the `focus` feature on
  clickable controls that are Tab stops (buttons, links, checkboxes and the like with a
  role).
- Injected input includes file drags from outside the app (`GPUI.Inspector.drop_files/4`):
  gpui's `FileDropEvent` enter, move, drop and exit, dispatched into the window as
  macOS, Windows and Linux X11 and Wayland deliver a file manager's drag, headless
  windows included. `UI.drop_target` is laid out for the inspector with the
  `file_drop` feature.
- Native displays implement the animation clock (`GPUI.Display.Native.clock/2`,
  `GPUI.Inspector.clock/3`) in every build: gpui's animation elements and springs,
  animated images, the native spinners and `motion_*` transitions, gpui-component's
  transitions, notifications, scrollbar fade and text caret read one process-global
  clock that can be paused, advanced, finished or resumed, and every window redraws
  at the new time. gpui and gpui-component now build from patched copies under
  `native/compat/` (`compat/README.md` lists the changes and how to re-sync them).
- Native hosts capture a window's pixels by rendering its last frame offscreen
  (`GPUI.Runtime.capture_window/3`, `GPUI.Inspector.screenshot/3`) on macOS,
  Windows, and Linux X11 and Wayland, without screen-capture tools or a visible
  window. Linux capture comes from patched copies of Zed's `gpui_linux` and
  `gpui_wgpu` crates shipped under `native/compat/`. Capture needs gpui's
  test-support features, so only development builds have it (any `MIX_ENV` but
  `prod` and `release`); production builds and precompiled artifacts leave it out.
- Inspected layouts include text inputs, and report which element has keyboard
  focus, each text input's current text, and the clip each element is painted in,
  so `GPUI.Inspector` knows what is focused, filled in and scrolled out of view.
  Injected input adds double clicks, window resize and activation, and moving or
  clearing keyboard focus.
- Headless windows: with `GPUI_HEADLESS=1` (or `config :gpui, headless: true`;
  `GPUI.Display.Native.headless?/0`) native windows are real platform windows that are
  never shown (macOS, Linux X11 and Wayland, Windows), never activate the app or take
  focus (no Dock icon on macOS) and never receive the system's mouse or keyboard,
  while layout, `GPUI.Inspector` input, focus, dialogs, menus, resizing, closing and
  development-build screenshots work as with visible windows. Activating a window
  makes it the app's active window without bringing anything forward; system file
  dialogs aren't shown (an unanswered one reads as cancelled), prompts render in the
  window, and the clipboard is the process's own. The inspector's `capabilities`
  reports `headless`. Nothing is handed to the system to open: URLs, files and
  revealed paths open no browser, app or file manager (the inspector's `opened` lists
  them), system notifications aren't posted, and the Dock menu, recent documents and
  URL scheme registrations are left alone.
- `GPUI.Display.Native.open_url/2`, `open_path/2` and `reveal_path/2` hand a URL to its
  handler, a file or folder to its default application, or a path to the file manager.
  While inspected, the display records each for `GPUI.Inspector.opened/2`.
- While inspected (`GPUI_INSPECT=1`), `GPUI.Display.Native.prompt_path/4` takes an
  answer queued with `GPUI.Inspector.file_chooser/3` instead of opening the system
  dialog; with nothing queued, the system dialog opens. The
  display keeps the installed menus for `GPUI.Inspector.menus/2` and `menu/3`.
- `ui_scale:` display option and `GPUI.Display.Native.set_ui_scale/2`: every template
  length, font size and component length is multiplied by the scale (like a browser's
  zoom); positions sent back to the app are divided by it, and the inspector stays in
  window points. A window's `size` and `min_size` are template points too: it opens at
  its size times the scale, and a window smaller than its minimum size at a new scale
  grows to it (on macOS the minimum the system enforces follows; on Windows and Linux it
  stays the one the window opened with). Each window's root view hears
  `handle_info({:ui_scale, scale}, assigns)` when the scale changes.
- `ui_scale: :system` (and `set_ui_scale(display, :system)`) follows the operating
  system's text size setting live: the display starts at it and lays every window out
  again whenever the user changes it. `GPUI.Display.Native.system_text_scale/0` reads
  it: Windows' Text size (`TextScaleFactor`, changes seen through the registry), macOS
  14+'s Accessibility › Display › Text size (seen through its preferences), GNOME's text
  scaling factor or KDE Plasma's font size through the XDG desktop portal (changes seen
  through its `SettingChanged` signal; without a portal `gsettings` or `kdeglobals` is
  read once). Elsewhere it is `1.0`. Under GNOME's X11 session, where GPUI's window scale
  (from `Xft.dpi`) already holds the text scaling factor the session started with, the
  display applies only the rest, so text isn't scaled twice.
- Native displays implement `c:GPUI.Display.environment/2` for the inspector: the
  app's UI scale, a simulated system text size that displays following the system react
  to as to a real change, a simulated light or dark appearance every window reports
  (window `:appearance` events fire as for a system switch; the vendored gpui gains
  `App::simulate_window_appearance`, `compat/gpui/PATCHES.md`), and the clipboard (the
  process's own when headless, the system's otherwise). The operating system's settings
  are never changed.

### Fixed

- A `<button>`'s default padding, rounding and cursor are applied before the element's
  own styles, so the template's classes (`px-1`, `py-0`, `rounded-none`…) override them.
- `mix gpui.test.native` started in `apps/gpui_native` says to run it from the
  repository root, with the command (paths made root-relative), before compiling
  anything; it failed compiling a sibling package with an unrelated error.
- Tab into a `text_input` focuses the text field itself, so typing after Tab lands in
  it; it focused a wrapper around the field that no typing reached.
- Shift+Tab leaves a `UI.input`: it stayed on the field, since the field and the wrapper
  giving it its role tracked the same focus handle and gpui counted it as two Tab stops
  (patched in `native/compat/gpui`, `PATCHES.md`).
- The native test harness lets the window draw its own root instead of drawing it a
  second time by hand. Opening a select (or any overlay drawn with `deferred`) in a
  native test no longer crashes the next frame ("ArenaRef after its Arena was cleared").
  `UI.select` is a test target by its id, like buttons, checkboxes and sliders.
- The package ships the workspace `Cargo.lock`, so building the NIF from source
  uses the Zed revision GPUI is tested against instead of Zed's current main
  branch, which no longer has the crates it needs.
- Text inputs select all, copy, cut and paste with Ctrl on Windows and Linux (Cmd
  on macOS); they answered only Cmd everywhere.
- `mix gpui.test.native` runs the deterministic native suite from the repository root;
  it did nothing there. Its harness lays the test window out at the session's size
  (it used the test display's) and moves a drag in steps (one move never started a GPUI
  drag), and buttons, checkboxes and sliders carry their id as test targets.
- Radio groups answer the arrow keys: the next or previous enabled option is checked,
  wrapping and skipping disabled options.
- `mix gpui.test.e2e` on Linux selects Lavapipe for Vulkan as well as GL; with a GPU's
  driver (NVIDIA) the test VM crashed on exit after every test had passed.
- A VM with native windows exits cleanly. When it halts (`System.stop/1`,
  `System.halt/1`, the end of `mix test` or `mix run`), GPUI closes its windows and
  stops before the VM exits, waiting up to 5 seconds (a warning on stderr says when it
  didn't stop in time; `GPUI_TRACE_HALT=1` reports when it did). Its thread used to keep
  drawing while the graphics driver shut down, and on Linux the exit sometimes crashed
  (SIGSEGV or SIGABRT) after every test had passed. `:erlang.halt/2` with `flush: false`
  and a crashing VM skip this step. On Windows the process exit stops GPUI's thread
  before anything else is torn down, so it isn't needed there.

### Compatibility

- Documented that native Windows windows require an interactive desktop session;
  OpenSSH sessions remain suitable for package and NIF validation.

## 0.2.0-rc.2 - 2026-09-03

### Added

- Added precompiled NIFs for Apple silicon macOS and x86-64 Windows MSVC, with
  vanilla and `gpui-component` variants for each platform.

### Compatibility

- Added no-Cargo native-host loading on Apple silicon macOS and x86-64 Windows
  alongside the existing x86-64 GNU/Linux support.

## 0.2.0-rc.1 - 2026-09-02

### Breaking changes

- Extracted native loading from `gpui` into this separately installed package.
- Native builds are complete immutable `:vanilla` or `:gpui_component` hosts;
  `GPUI.Native.Backend.host_info/0` reports the loaded artifact identity.

### Added

- Added separate verified precompiled archives for vanilla and
  `gpui-component` hosts.
- Added source fallback and no-Cargo loading for supported precompiled
  consumers.
- Added native application identity propagation and typed host capability
  inspection.

### Changed

- Native source packages resolve `gpui_core` and `gpui_components` from their
  coordinated Hex package sources while preserving host-specific dependency
  graphs.

### Compatibility

- Precompiled x86-64 Linux hosts target NIF ABI 2.15 and require no GLIBC newer
  than 2.35.
