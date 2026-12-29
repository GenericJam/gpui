defmodule GPUI.Native.Backend do
  @moduledoc """
  Internal adapter for the configured native backend.

  The adapter verifies backend availability before dispatch so higher-level APIs
  can return a structured error when `gpui_native` is absent. It is documented
  for maintainers but excluded from the package's public API reference.
  """

  @default_backend GPUI.Native.NIF

  @doc "Returns the configured native backend module."
  @spec module() :: module()
  def module do
    Application.get_env(:gpui, :native_backend, @default_backend)
  end

  @type backend_error :: :native_backend_unavailable

  @doc "Reports whether the configured backend loaded a native implementation."
  @spec available?() :: boolean()
  def available? do
    backend = module()

    Code.ensure_loaded?(backend) and function_exported?(backend, :compiled?, 0) and
      backend.compiled?()
  end

  @doc "Calls a backend operation or returns `{:error, :native_backend_unavailable}`."
  @spec call(atom(), [term()]) :: term()
  def call(function, arguments) when is_atom(function) and is_list(arguments) do
    if available?() do
      apply(module(), function, arguments)
    else
      {:error, :native_backend_unavailable}
    end
  end

  @doc "Decodes encoded image bytes through the configured native backend."
  def decode_image(bytes), do: call(:decode_image, [bytes])

  @doc "Decodes encoded image bytes shrunk to fit within a box, honouring EXIF orientation."
  def decode_image_thumbnail(bytes, max_width, max_height),
    do: call(:decode_image_thumbnail, [bytes, max_width, max_height])

  @doc "Creates a native text-buffer resource."
  def text_buffer_new(text, revision, selections),
    do: call(:text_buffer_new, [text, revision, selections])

  @doc "Returns a native text-buffer snapshot."
  def text_buffer_snapshot(buffer), do: call(:text_buffer_snapshot, [buffer])

  @doc "Applies a transaction to a native text buffer."
  def text_buffer_transact(buffer, transaction),
    do: call(:text_buffer_transact, [buffer, transaction])

  @doc "Undoes a native text-buffer transaction."
  def text_buffer_undo(buffer, base_revision),
    do: call(:text_buffer_undo, [buffer, base_revision])

  @doc "Redoes a native text-buffer transaction."
  def text_buffer_redo(buffer, base_revision),
    do: call(:text_buffer_redo, [buffer, base_revision])

  @doc "Returns the loaded native host identity."
  def host_info, do: call(:host_info, [])

  @doc "Describes the loaded native library: build variant, features, source, commit, path."
  def native_build, do: call(:native_build, [])

  @doc """
  The precompiled release artifact the backend loads (`version`, `target`, `variant`,
  `artifact`, `checksum`; see `GPUI.Native.NIF.precompiled/0`), or `nil` when it was
  built from source or has no native code.
  """
  @spec precompiled() :: map() | nil
  def precompiled do
    backend = module()
    if available?() and function_exported?(backend, :precompiled, 0), do: backend.precompiled()
  end

  @doc "Sets the process-global native application identity."
  def set_app_identity(identifier, name), do: call(:set_app_identity, [identifier, name])

  @doc "Decodes PNG files (and an optional small icon for sizes of 32 px and below) and makes them the native application icon."
  def set_app_icon(paths, small_path), do: call(:set_app_icon, [paths, small_path])

  @doc "The size of an icon PNG as the native library decodes it, or why it can't."
  def check_app_icon(path), do: call(:check_app_icon, [path])

  @doc "The packaging icons (`.ico`, `.icns`, hicolor PNGs) made from a master icon PNG and optional small icon PNG."
  def package_app_icon(path, small_path), do: call(:package_app_icon, [path, small_path])

  @doc "Starts one native runtime namespace."
  def start_runtime, do: call(:start_runtime, [])

  @doc "Stops one native runtime namespace."
  def stop_runtime(runtime), do: call(:stop_runtime, [runtime])

  @doc "Opens a native window from a serialized window snapshot."
  def open_window(runtime, window), do: call(:open_window, [runtime, window])

  @doc "Updates one native window's element tree."
  def update_window(runtime, window_id, tree),
    do: call(:update_window, [runtime, window_id, tree])

  @doc "Closes one native window."
  def close_window(runtime, window_id), do: call(:close_window, [runtime, window_id])

  @doc "Waits for a native window frame."
  def await_frame(runtime, window_id, timeout),
    do: call(:await_frame, [runtime, window_id, timeout])

  @doc "Returns a native window's current frame generation."
  def frame_token(runtime, window_id), do: call(:frame_token, [runtime, window_id])

  @doc "Waits for a native frame newer than the supplied generation."
  def await_frame_after(runtime, window_id, generation, timeout),
    do: call(:await_frame_after, [runtime, window_id, generation, timeout])

  @doc """
  Changes the native component theme; `colors` (name and 0xRRGGBB) and, unless nil,
  `overlay_opacity` replace its own.
  """
  def set_theme(runtime, mode, colors, overlay_opacity),
    do: call(:set_theme, [runtime, mode, colors, overlay_opacity])

  @doc "Registers font files with the native text system and sets the default family."
  def set_fonts(runtime, paths, family), do: call(:set_fonts, [runtime, paths, family])

  @doc "Sets the display's UI scale: template lengths are multiplied by it as windows render."
  def set_ui_scale(runtime, scale), do: call(:set_ui_scale, [runtime, scale])

  @doc "Installs the application menus (system menu bar on macOS, in-window elsewhere)."
  def set_menus(runtime, lines), do: call(:set_menus, [runtime, lines])

  @doc "Brings a window and the app to the front, taking focus (on Windows through a synthetic Alt key)."
  def activate_window(runtime, window_id), do: call(:activate_window, [runtime, window_id])

  @doc "Asks for attention without taking focus (taskbar flash, Dock bounce); nothing if the window is active."
  def request_window_attention(runtime, window_id),
    do: call(:request_window_attention, [runtime, window_id])

  @doc "Has screen readers announce `text` once in a window (`polite` or `assertive`)."
  def announce(runtime, window_id, text, politeness),
    do: call(:announce, [runtime, window_id, text, politeness])

  @doc """
  Shows the system open or save dialog for a window; the chosen paths arrive later as a
  `:change` event named `event` (see `GPUI.Display.Native.prompt_path/4`).
  """
  def prompt_path(runtime, window_id, event, mode, directory, name),
    do: call(:prompt_path, [runtime, window_id, event, mode, directory, name])

  @doc """
  Hands `target` to the system: `kind` `"url"` opens a URL with its handler, `"path"` a
  file or folder with its default application, `"reveal"` shows a path in the file
  manager (see `GPUI.Display.Native.open_url/2`). Headless apps hand nothing over.
  """
  def system_open(runtime, kind, target), do: call(:system_open, [runtime, kind, target])

  @doc """
  The last complete frame's layout of a window's identified elements (`GPUI.Inspector`);
  the first call turns layout recording on.
  """
  def inspect_layout(runtime, window_id), do: call(:inspect_layout, [runtime, window_id])

  @doc "A window's platform, screen bounds (points), scale and focus (`GPUI.Inspector`)."
  def inspect_window(runtime, window_id), do: call(:inspect_window, [runtime, window_id])

  @doc """
  A window's pixels as PNG, rendered offscreen by gpui (`GPUI.Inspector`): `rect` is `[]`
  for the whole window or `[x, y, width, height]` in window points.
  """
  def capture_window(runtime, window_id, rect),
    do: call(:capture_window, [runtime, window_id, rect])

  @doc """
  The animation clock of every window (`GPUI.Inspector.clock/3`): `action` is
  `"status"`, `"pause"`, `"resume"`, `"finish"` or `"advance"` (by `milliseconds`);
  `caret` is `"hide"`, `"initial"` or `""` for the action's default. Returns
  `{:ok, %{state:, now_ms:, caret:}}`.
  """
  def clock(runtime, action, milliseconds, caret),
    do: call(:clock, [runtime, action, milliseconds, caret])

  @doc """
  The system's text size setting as a scale (`GPUI.Display.Native.system_text_scale/0`):
  `action` `"read"`, `"follow"` / `"unfollow"` (the calling process is sent
  `{:gpui_system_text_scale, scale}` whenever it changes) or `"simulate"` with `scale`
  (`0.0`: the system's setting again). Returns `{:ok, {scale, simulated}}`.
  """
  def text_scale(action, scale), do: call(:text_scale, [action, scale])

  @doc """
  Whether windows can be captured (`capture_window/3`): `{:ok, nil}`, or
  `{:error, reason}` for a build without window capture or a platform whose windows
  don't render (Linux without a display).
  """
  def capture_support, do: call(:capture_support, [])

  @doc """
  The light or dark appearance the app's windows report (`GPUI.Inspector.appearance/2`):
  `mode` `""` reads it, `"light"` or `"dark"` simulates it, `"system"` follows the
  system's again. Returns `{:ok, {"light" | "dark", simulated}}`.
  """
  def appearance(runtime, mode), do: call(:appearance, [runtime, mode])

  @doc """
  The app's clipboard (`GPUI.Inspector.clipboard/2`): `action` `"read"`, `"write"` (`text`)
  or `"clear"`. Returns `{:ok, text | nil}`, its text after.
  """
  def clipboard(runtime, action, text), do: call(:clipboard, [runtime, action, text])

  @doc """
  A window's frames after the first `since` it drew and the process's resident memory
  (`GPUI.Inspector.perf/2`): `{:ok, %{frames:, durations_ms:, dropped:, resident_bytes:}}`.
  """
  def frame_times(runtime, window_id, since),
    do: call(:frame_times, [runtime, window_id, since])

  @doc """
  Crashes this OS process on purpose, to test crash reports: `"panic"` (a panic that
  can't unwind, so the process aborts), `"segv"` or `"abort"`, on a thread named
  `gpui-test-crash`, shortly after returning `{:ok, kind}`. `"caught"` panics in the call
  itself, which recovers from it and raises (`ErlangError` `:nif_panicked`): not a crash.
  Development builds only; others return `{:error, reason}`.
  """
  def test_crash(kind) when kind in ["panic", "segv", "abort", "caught"],
    do: call(:test_crash, [kind])

  @doc """
  Real platform input the runtime's windows received (`GPUI.Inspector.record_start/2`):
  `action` `"start"` clears and starts observing, `"drain"` returns what was observed
  since, `"stop"` returns it and stops. Returns `{:ok, [input]}`.
  """
  def observe_input(runtime, action), do: call(:observe_input, [runtime, action])

  @doc """
  A window as the operating system's accessibility API shows it to screen readers
  (`GPUI.Inspector.os_a11y/2`): `{:ok, %{platform:, api:, foreground:, nodes: [...]}}`,
  each node the platform's description of an element with its `parent`'s position in the
  list. Windows (UI Automation), macOS (NSAccessibility) and Linux (AT-SPI) so far;
  elsewhere `{:error,
  "os_accessibility_unsupported: ..."}`.
  """
  def os_accessibility(runtime, window_id), do: call(:os_accessibility, [runtime, window_id])

  @doc """
  Dispatches pointer or key input into a window as its platform would (`GPUI.Inspector`):
  `names` is `[kind, button, key]`, `numbers` is `[x, y, delta_x, delta_y]`.
  """
  def inject_input(runtime, window_id, names, numbers, modifiers),
    do: call(:inject_input, [runtime, window_id, names, numbers, modifiers])

  @doc "Installs a renderer resource in a native runtime."
  def put_resource(runtime, resource_id, resource),
    do: call(:put_resource, [runtime, resource_id, resource])

  @doc "Drops a renderer resource from a native runtime."
  def drop_resource(runtime, resource_id), do: call(:drop_resource, [runtime, resource_id])

  @doc "Opens a streamed image resource in a native runtime; returns its handle."
  def stream_open(runtime, stream_id), do: call(:stream_open, [runtime, stream_id])

  @doc """
  Pushes a frame to a streamed image resource: `format` is `"rgba"`, `"bgra"`, `"nv12"`,
  `"yuy2"` or `"jpeg"`; raw formats give their size and row `stride` (`0`: unpadded).
  """
  def stream_push(stream, data, format, width, height, stride),
    do: call(:stream_push, [stream, data, format, width, height, stride])

  @doc "Closes a streamed image resource."
  def stream_close(stream), do: call(:stream_close, [stream])

  @doc "What became of a streamed image resource's frames."
  def stream_stats(stream), do: call(:stream_stats, [stream])

  @doc "Waits until a window drew a stream's frame `seq` or a later one."
  def stream_await(stream, seq, timeout_ms), do: call(:stream_await, [stream, seq, timeout_ms])

  @doc "Drains pending native events."
  def drain_events(runtime), do: call(:drain_events, [runtime])

  @doc "Injects one normalized event into a native runtime."
  def inject_event(runtime, event), do: call(:inject_event, [runtime, event])

  @doc "Starts a deterministic native-test session with its window's commands."
  def native_test_start(width, height, commands, release_focus),
    do: call(:native_test_start, [width, height, commands, release_focus])

  @doc "Renders an element tree into a deterministic native-test session."
  def native_test_render(session, tree), do: call(:native_test_render, [session, tree])

  @doc "Resizes a deterministic native-test session."
  def native_test_resize(session, width, height),
    do: call(:native_test_resize, [session, width, height])

  @doc "Returns target bounds from a deterministic native-test session."
  def native_test_bounds(session, target), do: call(:native_test_bounds, [session, target])

  @doc "Focuses a target in a deterministic native-test session."
  def native_test_focus(session, target), do: call(:native_test_focus, [session, target])

  @doc "Clicks a target in a deterministic native-test session."
  def native_test_click(session, target), do: call(:native_test_click, [session, target])

  @doc "Moves the pointer over a target in a deterministic native-test session."
  def native_test_hover(session, target), do: call(:native_test_hover, [session, target])

  @doc "Drags between native-test coordinates."
  def native_test_drag(session, x1, y1, x2, y2),
    do: call(:native_test_drag, [session, x1, y1, x2, y2])

  @doc "Clicks native-test coordinates."
  def native_test_click_at(session, x, y), do: call(:native_test_click_at, [session, x, y])

  @doc "Scrolls a target in a deterministic native-test session."
  def native_test_scroll(session, target, delta_x, delta_y),
    do: call(:native_test_scroll, [session, target, delta_x, delta_y])

  @doc "Types text into the focused deterministic native-test control."
  def native_test_input(session, text), do: call(:native_test_input, [session, text])

  @doc """
  Presses a semantic key in a deterministic native-test session, with `repeats`
  auto-repeated key downs before its release.
  """
  def native_test_key(session, key, repeats),
    do: call(:native_test_key, [session, key, repeats])

  @doc "Advances a deterministic native-test clock."
  def native_test_advance(session, milliseconds),
    do: call(:native_test_advance, [session, milliseconds])

  @doc "Runs a deterministic native-test session until idle."
  def native_test_idle(session), do: call(:native_test_idle, [session])

  @doc "Drains deterministic native-test events."
  def native_test_events(session), do: call(:native_test_events, [session])

  @doc "Returns a deterministic native-test session's accessibility tree."
  def native_test_accessibility(session), do: call(:native_test_accessibility, [session])

  @doc "Stops a deterministic native-test session."
  def native_test_stop(session), do: call(:native_test_stop, [session])
end
