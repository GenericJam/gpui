defmodule GPUI.Display.Native do
  @moduledoc """
  Local display backed by the native Rust GPUI runtime.

  A display owns one native runtime namespace while sharing the process-global
  GPUI application loop with other native displays.

  Options:

    * `:theme` - `:light` or `:dark` component theme;
    * `:theme_colors` - the application's own colours for the component theme, by mode:
      `%{light: %{primary: 0x0F766E}, dark: %{primary: 0x2DD4BF}}`. The display starts
      with those of `:theme` (`:light` without one) and `set_theme/2` applies the other
      mode's. An unknown name or a value that isn't 0xRRGGBB stops the display from
      starting, with an error naming it. The theme is the native application's: the last
      display to apply one sets the colours of every native window in the VM, also after
      it stops. A display given `:theme` without `:theme_colors` goes back to the default
      colours; one given neither keeps those in use. "Themes" in the layout, styling and
      presentation guide lists the names;
    * `:fonts` - font files (TTF/OTF paths) to register with the native text system;
    * `:font_family` - default font family for every window, e.g. a family from `:fonts`;
    * `:ui_scale` - how much bigger than written every window's template lengths are, like
      a browser's zoom (default `1.0`): sizes, font sizes, spacing, radii and borders are
      multiplied by it, so text and its boxes grow together. Window sizes and the
      inspector stay in window points. Geometry sent to the app (bounds, pointer, transfer
      and text geometry events) is in template points, window points divided by the scale,
      and labelled `coordinate_space: "template_points"` where it carries a label.
      A window's `size` and `min_size` are template points too: it opens at its size
      times the scale, and when the scale changes a window smaller than its minimum size
      at the new scale grows to it. `:system` follows the operating system's text size
      setting (`system_text_scale/0`): the display starts at it and, whenever the setting
      changes, lays every window out again at the new value. Each window's root view
      hears `handle_info({:ui_scale, scale}, assigns)` whenever the scale changes after
      start. `set_ui_scale/2` changes it later.

  Fonts are registered when the display starts; the family applies to every native
  window (component host).

  While inspection is on (`GPUI.Inspector.Server.enabled?/0`) the display keeps the
  installed menus, file dialog answers an agent queued and what the app opened with
  `open_url/2`, `open_path/2` and `reveal_path/2` (`GPUI.Inspector.NativeUI`):
  `prompt_path/4` takes a queued answer instead of opening the system dialog.

  With `GPUI_HEADLESS=1` (or `config :gpui, headless: true`) windows are never shown:
  see `headless?/0`.

  On macOS and Linux, when the VM halts (`System.stop/1`, `System.halt/1`, the end of
  `mix test` or `mix run`), the native application closes every window and stops, for up
  to 5 seconds, before the VM exits. `:erlang.halt/2` with `flush: false` skips this step.
  On Windows the process exit ends the application's thread first, so nothing is needed.
  """

  use GenServer
  require Logger

  alias GPUI.Display.Native.ThemeColors
  alias GPUI.Inspector.NativeUI

  @behaviour GPUI.Display

  @impl GPUI.Display
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  @doc """
  Whether native windows are headless: `GPUI_HEADLESS=1` or `config :gpui, headless: true`.

  Headless windows are real platform windows that are never shown, never take
  activation or focus from the system and never receive the system's mouse or keyboard;
  the app has no Dock icon on macOS. Layout, input injected by `GPUI.Inspector`, focus,
  dialogs, menus, resizing, closing and (in development builds) screenshots work as with
  visible windows. Activating a window makes it the app's active window without
  bringing anything forward. System file dialogs are not shown: an unanswered one reads
  as cancelled (queue answers with `GPUI.Inspector.file_chooser/2`). URLs and files the
  app opens or reveals are not handed to the system (`GPUI.Inspector.opened/2` lists
  them), and system notifications are not posted. The clipboard is the process's own.
  The native application reads this once, when it starts.
  """
  @spec headless?() :: boolean()
  def headless?,
    do:
      System.get_env("GPUI_HEADLESS") == "1" or
        Application.get_env(:gpui, :headless, false) == true

  # A sync that opens a window waits (natively, up to 30 s) for it to be created, which
  # software rendering can be slow at; every other native command keeps its own 5 s limit.
  @sync_timeout 40_000
  # Trees kept per window for layouts to name the one their frame drew, once something
  # reads layouts (before, only the latest): every tree since the one the window's last
  # layout read drew (a later layout draws one of those), up to this many.
  @kept_trees 64

  @impl GPUI.Display
  def sync(display, snapshot), do: GenServer.call(display, {:sync, snapshot}, @sync_timeout)

  @impl GPUI.Display
  def drain_events(display), do: GenServer.call(display, :drain_events)

  @impl GPUI.Display
  def inject_event(display, event), do: GenServer.call(display, {:inject_event, event})

  @impl GPUI.Display
  def presentation_capabilities(_display) do
    supports = [
      {:edge_fade, [:linear_gradient, :theme_background]},
      {:frost, [:solid_fallback, :translucent_fallback, :reduced_transparency]},
      {:paint, [:rect, :line]}
    ]

    {:ok,
     Enum.map(supports, fn {id, capabilities} ->
       contract = GPUI.Schema.extension(id)
       {:ok, support} = GPUI.Schema.Extension.Support.new(id, contract.version, capabilities)
       support
     end)}
  end

  @doc "Waits until a complete native frame has followed the current window state."
  @spec await_frame(GenServer.server(), pos_integer(), pos_integer()) ::
          :ok | {:error, term()}
  @impl GPUI.Display
  def await_frame(display, window_id, timeout \\ 5_000)
      when is_integer(window_id) and window_id > 0 and is_integer(timeout) and timeout > 0 do
    GenServer.call(display, {:await_frame, window_id, timeout}, timeout + 1_000)
  end

  @doc "Returns the latest completed native frame generation for a window."
  @spec frame_token(GenServer.server(), pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  @impl GPUI.Display
  def frame_token(display, window_id) when is_integer(window_id) and window_id > 0 do
    GenServer.call(display, {:frame_token, window_id})
  end

  @doc "Waits for a native frame completed after the supplied generation."
  @spec await_frame_after(GenServer.server(), pos_integer(), non_neg_integer(), pos_integer()) ::
          :ok | {:error, term()}
  @impl GPUI.Display
  def await_frame_after(display, window_id, generation, timeout \\ 5_000)
      when is_integer(window_id) and window_id > 0 and is_integer(generation) and generation >= 0 and
             is_integer(timeout) and timeout > 0 do
    GenServer.call(
      display,
      {:await_frame_after, window_id, generation, timeout},
      timeout + 1_000
    )
  end

  @doc """
  A window's last frame layout (`c:GPUI.Display.inspect_layout/2`) with the `generation`
  of the tree that frame drew and that tree (`:tree`; nil when the window has had more
  trees since than this display keeps, or no `:tree` when the frame drew an open dialog's
  content from another tree than the window's).
  """
  @impl GPUI.Display
  def inspect_layout(display, window_id) when is_integer(window_id) and window_id > 0,
    do: GenServer.call(display, {:inspect_layout, window_id})

  @impl GPUI.Display
  def inspect_window(display, window_id) when is_integer(window_id) and window_id > 0,
    do: GenServer.call(display, {:inspect_window, window_id})

  @impl GPUI.Display
  def capture_window(display, window_id, opts)
      when is_integer(window_id) and window_id > 0 and is_list(opts) do
    rect =
      case Keyword.get(opts, :rect) do
        nil -> []
        {x, y, w, h} -> Enum.map([x, y, w, h], &(&1 / 1))
      end

    GenServer.call(display, {:capture_window, window_id, rect}, 30_000)
  end

  @doc """
  Whether windows can be captured: not by a build without window capture (`MIX_ENV=prod`
  or `release`), nor on Linux without a display (neither `DISPLAY` nor `WAYLAND_DISPLAY`
  set), where GPUI's headless platform has windows that draw nothing; run the app under a
  display there, e.g. `xvfb-run`.
  """
  @impl GPUI.Display
  def capture_support(_display) do
    case GPUI.Native.Backend.capture_support() do
      {:ok, nil} ->
        :ok

      {:error, "capture_unsupported" <> _} ->
        {:error, "this native library was built without window capture (MIX_ENV=prod or release)"}

      {:error, "capture_unavailable: " <> reason} ->
        {:error, reason}

      {:error, reason} ->
        {:error, to_string(reason)}
    end
  end

  @impl GPUI.Display
  def inject_input(display, window_id, input)
      when is_integer(window_id) and window_id > 0 and is_map(input),
      do: GenServer.call(display, {:inject_input, window_id, input})

  @impl GPUI.Display
  def native_ui(display, request), do: GenServer.call(display, {:native_ui, request})

  @doc """
  The animation clock (`c:GPUI.Display.clock/2`, `GPUI.Inspector.clock/3`). It is the
  native application's, so it applies to every window of every native display; the
  call returns once this display's windows have drawn a frame at the new time.
  """
  @impl GPUI.Display
  def clock(display, request),
    do: GenServer.call(display, {:clock, clock_args(request)}, 20_000)

  @doc """
  Real platform input the windows received (`c:GPUI.Display.observe_input/2`,
  `GPUI.Inspector.record_start/2`). Windows of a headless display get none.
  """
  @impl GPUI.Display
  def observe_input(display, action) when action in [:start, :drain, :stop],
    do: GenServer.call(display, {:observe_input, Atom.to_string(action)})

  @doc """
  A window's frame times and the process's resident memory (`c:GPUI.Display.frame_times/3`,
  `GPUI.Inspector.perf/2`): each frame is timed from its root view's render to the end of
  its paint.
  """
  @impl GPUI.Display
  def frame_times(display, window_id, since)
      when is_integer(window_id) and window_id > 0 and is_integer(since) and since >= 0,
      do: GenServer.call(display, {:frame_times, window_id, since})

  @doc """
  A window as the platform's accessibility API shows it to screen readers
  (`c:GPUI.Display.os_accessibility/2`, `GPUI.Inspector.os_a11y/2`): UI Automation's
  control view on Windows, the NSAccessibility tree (read in-process, no Accessibility
  permission needed) on macOS, and the AT-SPI tree over D-Bus on Linux. Reading it turns
  the window's accessibility on, as a screen reader does; a window whose last frame was
  drawn with it off is drawn again first. On Linux AccessKit exposes the app only while
  the session's AT-SPI `ScreenReaderEnabled` is on; with it off the read fails and says
  so.
  """
  @impl GPUI.Display
  def os_accessibility(display, window_id) when is_integer(window_id) and window_id > 0,
    do: GenServer.call(display, {:os_accessibility, window_id}, 30_000)

  @doc """
  Opens a streamed image resource (`c:GPUI.Display.open_stream/3`,
  `GPUI.Runtime.stream_resource/3`). Its frames go from `GPUI.Stream.push/3` to the native
  runtime directly; a thread of the stream's own decodes them.
  """
  @impl GPUI.Display
  def open_stream(display, id, opts) when is_binary(id) and is_list(opts),
    do: GenServer.call(display, {:open_stream, id, opts})

  @doc false
  # Closes a stream it opened and lets go of it (`GPUI.Stream.close/1`).
  def close_stream(display, stream), do: GenServer.call(display, {:close_stream, stream})

  defp clock_args(:status), do: {"status", 0, ""}

  defp clock_args({action, caret}) when action in [:pause, :resume, :finish],
    do: {Atom.to_string(action), 0, clock_caret(caret)}

  defp clock_args({:advance, ms, caret}) when is_integer(ms) and ms >= 0,
    do: {"advance", ms, clock_caret(caret)}

  defp clock_caret(caret) when caret in [:hide, :initial], do: Atom.to_string(caret)

  @doc """
  Changes the process-global native component theme, with this display's `:theme_colors`
  for that mode, and refreshes every window.
  """
  @spec set_theme(GenServer.server(), :light | :dark) :: :ok | {:error, term()}
  def set_theme(display, mode) when mode in [:light, :dark],
    do: GenServer.call(display, {:set_theme, mode})

  @doc """
  Changes the display's UI scale (see the `:ui_scale` option) and lays every window out
  again at it. `:system` follows the system's text size from now on; a number stops
  following it.
  """
  @spec set_ui_scale(GenServer.server(), number() | :system) :: :ok | {:error, term()}
  def set_ui_scale(display, :system),
    do: GenServer.call(display, {:set_ui_scale, :system}, @sync_timeout)

  def set_ui_scale(display, scale) when is_number(scale) and scale > 0,
    do: GenServer.call(display, {:set_ui_scale, scale}, @sync_timeout)

  @doc """
  The operating system's text size setting as a scale, `1.0` at the default size; what
  `ui_scale: :system` follows.

    * Windows: Settings › Accessibility › Text size (100–225 %).
    * macOS 14 and later: System Settings › Accessibility › Display › Text size, as its
      point size over the 13 pt default. Earlier macOS has no such setting: `1.0`.
    * Linux: GNOME's text scaling factor (Settings › Accessibility › Large Text, or
      `org.gnome.desktop.interface text-scaling-factor`), else KDE Plasma's general font
      size over its 10 pt default, read through the XDG desktop portal. Without a portal,
      `gsettings` (or `~/.config/kdeglobals` under KDE) is read instead, and changes are
      not seen until the display starts again. Other desktops: `1.0`. xdg-desktop-portal
      offers the setting only with a backend for the session: outside GNOME or KDE, or
      with `XDG_CURRENT_DESKTOP` unset, `~/.config/xdg-desktop-portal/portals.conf` has to
      name one (`[preferred]` `default=gnome;gtk`) for changes to be followed.

  This is the setting itself. `ui_scale: :system` applies what GPUI's window scale doesn't
  already: under GNOME's X11 session the window scale follows `Xft.dpi`, which the session
  sets to 96 × the text scaling factor × its own scale, so the factor it had when GPUI
  started is already in every window. There the display's UI scale is the setting divided
  by that factor (1.0 at start; 1.2 after the user goes from 1.25 to 1.5), and that is the
  scale views hear (`{:ui_scale, scale}`) and `GPUI.Inspector.ui_scale/2` reports. Elsewhere
  the two are equal. While `GPUI.Inspector.text_scale/2` simulates a setting, this returns
  the simulated one.
  """
  @spec system_text_scale() :: float()
  def system_text_scale do
    case GPUI.Native.Backend.text_scale("read", 0.0) do
      {:ok, {scale, _simulated}} -> scale
      {:error, _reason} -> 1.0
    end
  end

  @doc """
  The app's UI scale, the system text size, the windows' light or dark appearance and the
  clipboard (`c:GPUI.Display.environment/2`, `GPUI.Inspector`). A simulated text size
  reaches every display following the system's (`ui_scale: :system`) as a change of the
  setting does, and a simulated appearance reaches every window as a change of the
  system's does; neither changes the operating system's settings. The text size, the
  appearance and the clipboard are the native application's, shared by its displays.
  Headless (`headless?/0`) the clipboard is the process's own; otherwise the system's.
  """
  @impl GPUI.Display
  def environment(display, request),
    do: GenServer.call(display, {:environment, request}, @sync_timeout)

  @typedoc "A menu item: `{label, command, shortcut | nil}` or `:separator`."
  @type menu_item :: {String.t(), String.t(), String.t() | nil} | :separator

  @doc """
  Installs the application menus: `[{"File", [{"Save as PDF…", "export", "primary-e"},
  :separator, ...]}, ...]`. On macOS they go in the system menu bar; on Windows and Linux
  a menu bar is drawn at the top of each window. Choosing an item (or pressing its
  shortcut) sends the command to the active window, like a window `shortcut`.

  The application has one set of menus. Setting them, from any runtime, replaces the
  installed ones and `[]` removes them; they belong to the runtime that set them last and
  go away when that runtime stops.
  """
  @spec set_menus(GenServer.server(), [{String.t(), [menu_item()]}]) :: :ok | {:error, term()}
  def set_menus(display, menus) when is_list(menus),
    do: GenServer.call(display, {:set_menus, menu_lines(menus)})

  @doc """
  Brings window `window_id` (and the app) to the front and gives it focus. On Windows this
  presses a synthetic Alt key so a background app may take the foreground; use
  `request_attention/2` when the user didn't ask for the window.
  """
  @spec activate(GenServer.server(), pos_integer()) :: :ok | {:error, term()}
  def activate(display, window_id) when is_integer(window_id) and window_id > 0,
    do: GenServer.call(display, {:activate, window_id})

  @doc """
  Asks for the user's attention to window `window_id` without taking focus: the taskbar
  button flashes (Windows), the Dock icon bounces (macOS), or the urgency hint is set (Linux
  on X11; nothing on Wayland). Nothing happens while the window is active.
  """
  @spec request_attention(GenServer.server(), pos_integer()) :: :ok | {:error, term()}
  def request_attention(display, window_id) when is_integer(window_id) and window_id > 0,
    do: GenServer.call(display, {:request_attention, window_id})

  @doc """
  Has screen readers announce `text` once in window `window_id`
  (`c:GPUI.Display.announce/4`, `GPUI.Runtime.announce/4`): a live region of its own,
  outside the window's template, that the platform's screen reader bridge announces as
  it appears (VoiceOver, Narrator/NVDA, Orca through AccessKit).
  """
  @impl GPUI.Display
  def announce(display, window_id, text, politeness)
      when is_integer(window_id) and window_id > 0 and is_binary(text) and
             politeness in [:polite, :assertive],
      do: GenServer.call(display, {:announce, window_id, text, politeness})

  @doc """
  Shows the system file dialog for window `window_id`. When the user closes it, the window's
  view gets `handle_event(event, %{value: paths})`: a list of chosen paths, or nil when
  cancelled (or the system couldn't show the dialog). Returns at once. While inspection is
  on, an answer an agent queued (`GPUI.Inspector.file_chooser/3`) is taken instead and no
  dialog opens; with none queued, the system dialog opens.

  Options: `mode:` `:open` (one file, the default), `:open_many`, `:folder` or `:save` (a path
  for a new file; the system asks before replacing one); `directory:` where a save dialog
  starts; `name:` the file name it suggests.
  """
  @spec prompt_path(GenServer.server(), pos_integer(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def prompt_path(display, window_id, event, opts \\ [])
      when is_integer(window_id) and window_id > 0 and is_binary(event) do
    mode = Keyword.get(opts, :mode, :open)

    unless mode in [:open, :open_many, :folder, :save],
      do: raise(ArgumentError, "prompt_path mode must be :open, :open_many, :folder or :save")

    request = [
      event,
      Atom.to_string(mode),
      Keyword.get(opts, :directory, ""),
      Keyword.get(opts, :name, "")
    ]

    GenServer.call(display, {:prompt_path, window_id, request})
  end

  @doc """
  Opens `url` with the system's handler for it: the default browser for `https:`, the
  mail client for `mailto:`, and so on. Returns at once.

  While inspection is on, the URL is recorded for `GPUI.Inspector.opened/2`. Headless
  (`headless?/0`), nothing is handed to the system: no browser opens.
  """
  @spec open_url(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def open_url(display, url) when is_binary(url),
    do: GenServer.call(display, {:system_open, :url, url})

  @doc """
  Opens the file or folder at `path` with its default application, as double-clicking it
  in the file manager does. Returns at once. Recorded and, headless, not handed to the
  system, as with `open_url/2`.
  """
  @spec open_path(GenServer.server(), Path.t()) :: :ok | {:error, term()}
  def open_path(display, path),
    do: GenServer.call(display, {:system_open, :path, Path.expand(path)})

  @doc """
  Shows `path` selected in the file manager (Finder, Explorer, the desktop's file
  manager). Returns at once. Recorded and, headless, not handed to the system, as with
  `open_url/2`.
  """
  @spec reveal_path(GenServer.server(), Path.t()) :: :ok | {:error, term()}
  def reveal_path(display, path),
    do: GenServer.call(display, {:system_open, :reveal, Path.expand(path)})

  @doc false
  def menu_lines(menus) do
    Enum.flat_map(menus, fn {name, items} ->
      ["menu\t" <> clean(name)] ++
        Enum.map(items, fn
          :separator ->
            "separator"

          {label, command, shortcut} ->
            Enum.join(["item", clean(label), clean(command), clean(shortcut || "")], "\t")
        end)
    end)
  end

  defp clean(text), do: String.replace(text, ["\t", "\n", "\r"], " ")

  @impl GenServer
  def init(opts) do
    identity = Keyword.get(opts, :application_identity)

    # The native application reads the environment when the first display starts it.
    if headless?(), do: System.put_env("GPUI_HEADLESS", "1")

    with :ok <- native_compiled(),
         {:ok, theme_colors} <- ThemeColors.parse(Keyword.get(opts, :theme_colors)),
         :ok <- initialize_identity(identity),
         :ok <- initialize_icon(identity, Keyword.get(opts, :application)),
         {:ok, runtime} <- GPUI.Native.Backend.start_runtime(),
         :ok <-
           initialize_fonts(
             runtime,
             Keyword.get(opts, :fonts, []),
             Keyword.get(opts, :font_family)
           ),
         :ok <- initialize_theme(runtime, Keyword.get(opts, :theme), theme_colors),
         {:ok, ui_scale} <- initialize_ui_scale(runtime, Keyword.get(opts, :ui_scale)) do
      native_ui = if GPUI.Inspector.Server.enabled?(), do: NativeUI.new()

      {:ok,
       Map.merge(
         %{
           runtime: runtime,
           windows: %{},
           # Each window's latest trees, newest first, by the generation the native window
           # gave them: a layout names the one its frame drew. More than the latest only
           # once a layout has been read (`inspected`).
           trees: %{},
           inspected: false,
           resources: %{},
           streams: %{},
           snapshot: nil,
           theme_colors: theme_colors,
           native_ui: native_ui
         },
         ui_scale
       )}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp initialize_fonts(_runtime, [], nil), do: :ok

  defp initialize_fonts(runtime, paths, family)
       when is_list(paths) and (is_nil(family) or (is_binary(family) and family != "")) do
    case GPUI.Native.Backend.set_fonts(runtime, Enum.map(paths, &to_string/1), family || "") do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:fonts_failed, reason}}
    end
  end

  defp initialize_fonts(_runtime, paths, family), do: {:error, {:invalid_fonts, paths, family}}

  @impl GenServer
  def terminate(_reason, state) do
    GPUI.Native.Backend.stop_runtime(state.runtime)
    :ok
  catch
    :error, _reason -> :ok
    :exit, _reason -> :ok
  end

  @impl GenServer
  def handle_call({:sync, snapshot}, _from, state) do
    case sync_snapshot(state, snapshot) do
      {:ok, state} -> {:reply, :ok, %{state | snapshot: snapshot}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:set_ui_scale, scale}, _from, state) do
    case set_ui_scale_state(state, scale) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:environment, request}, _from, state) do
    case environment_request(state, request) do
      {:ok, reply, state} -> {:reply, {:ok, reply}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:drain_events, _from, state) do
    case GPUI.Native.Backend.drain_events(state.runtime) do
      {:ok, events} ->
        state = forget_closed_windows(state, events)
        native_ui = state.native_ui && NativeUI.note_events(state.native_ui, events)
        # Changes of the UI scale since the last drain, for the windows' root views.
        events = events ++ state.ui_scale_events
        {:reply, {:ok, events}, %{state | native_ui: native_ui, ui_scale_events: []}}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:inject_event, event}, _from, state) do
    {:reply, GPUI.Native.Backend.inject_event(state.runtime, event), state}
  end

  def handle_call({:await_frame, window_id, timeout}, from, state) do
    async_frame_reply(from, fn ->
      GPUI.Native.Backend.await_frame(state.runtime, window_id, timeout)
    end)

    {:noreply, state}
  end

  def handle_call({:frame_token, window_id}, _from, state) do
    reply =
      case GPUI.Native.Backend.frame_token(state.runtime, window_id) do
        {:ok, generation} -> {:ok, generation}
        {:error, "unknown_window"} -> {:error, :window_not_found}
        {:error, "gpui_command_timeout"} -> {:error, :timeout}
        {:error, "gpui_runtime_stopped"} -> {:error, :runtime_stopped}
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:await_frame_after, window_id, generation, timeout}, from, state) do
    async_frame_reply(from, fn ->
      GPUI.Native.Backend.await_frame_after(state.runtime, window_id, generation, timeout)
    end)

    {:noreply, state}
  end

  def handle_call({:activate, window_id}, _from, state) do
    reply =
      case GPUI.Native.Backend.activate_window(state.runtime, window_id) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:prompt_path, window_id, [event, mode, directory, name]}, _from, state) do
    case state.native_ui && NativeUI.prompt(state.native_ui) do
      {:answer, value, native_ui} ->
        request = %{window_id: window_id, event: event}
        {:reply, deliver(state, request, value), %{state | native_ui: native_ui}}

      :system_dialog ->
        Logger.info(
          if headless?(),
            do:
              "GPUI inspector: no file_chooser answer queued; headless, so it reads as cancelled",
            else: "GPUI inspector: no file_chooser answer queued; the system dialog opens"
        )

        reply = system_prompt(state, window_id, [event, mode, directory, name])

        native_ui =
          if reply == :ok,
            do: NativeUI.system_prompt(state.native_ui, %{window_id: window_id, event: event}),
            else: state.native_ui

        {:reply, reply, %{state | native_ui: native_ui}}

      nil ->
        {:reply, system_prompt(state, window_id, [event, mode, directory, name]), state}
    end
  end

  # The layout of the window's last frame with the tree that frame drew (`:tree`, nil when
  # no longer kept), for `GPUI.Inspector` to pair the two exactly. Trees older than that
  # one are no frame's any more: they go.
  def handle_call({:inspect_layout, window_id}, _from, state) do
    case GPUI.Native.Backend.inspect_layout(state.runtime, window_id) do
      {:ok, %{generation: generation} = layout} when generation > 0 ->
        layout = Map.put(layout, :tree, drawn_tree(state, window_id, generation))
        state = forget_trees_before(%{state | inspected: true}, window_id, generation)
        {:reply, {:ok, layout}, state}

      other ->
        {:reply, other, state}
    end
  end

  def handle_call({:inspect_window, window_id}, _from, state) do
    reply =
      case GPUI.Native.Backend.inspect_window(state.runtime, window_id) do
        {:error, "unknown_window"} -> {:error, :window_not_found}
        other -> other
      end

    {:reply, reply, state}
  end

  def handle_call({:capture_window, window_id, rect}, _from, state) do
    reply =
      case GPUI.Native.Backend.capture_window(state.runtime, window_id, rect) do
        {:error, "unknown_window"} -> {:error, :window_not_found}
        {:error, "capture_unsupported" <> _} -> {:error, :capture_not_built}
        {:error, "capture_unavailable: " <> reason} -> {:error, {:capture_unavailable, reason}}
        other -> other
      end

    {:reply, reply, state}
  end

  def handle_call({:inject_input, window_id, input}, _from, state) do
    # A file drag's paths follow the kind, button and key.
    names =
      [Map.fetch!(input, :kind), Map.get(input, :button) || "", Map.get(input, :key) || ""] ++
        (Map.get(input, :paths) || [])

    numbers = Enum.map([:x, :y, :delta_x, :delta_y, :clicks], &((Map.get(input, &1) || 0) / 1))

    reply =
      case GPUI.Native.Backend.inject_input(
             state.runtime,
             window_id,
             names,
             numbers,
             Map.get(input, :modifiers) || []
           ) do
        {:ok, _} -> :ok
        {:error, "unknown_window"} -> {:error, :window_not_found}
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:announce, window_id, text, politeness}, _from, state) do
    reply =
      case GPUI.Native.Backend.announce(
             state.runtime,
             window_id,
             text,
             Atom.to_string(politeness)
           ) do
        {:ok, _} -> :ok
        {:error, "unknown_window"} -> {:error, :window_not_found}
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:request_attention, window_id}, _from, state) do
    reply =
      case GPUI.Native.Backend.request_window_attention(state.runtime, window_id) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:set_menus, lines}, _from, state) do
    reply =
      case GPUI.Native.Backend.set_menus(state.runtime, lines) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end

    state =
      if reply == :ok and state.native_ui,
        do: %{state | native_ui: NativeUI.put_menus(state.native_ui, lines)},
        else: state

    {:reply, reply, state}
  end

  def handle_call({:system_open, kind, target}, _from, state) do
    reply =
      case GPUI.Native.Backend.system_open(state.runtime, Atom.to_string(kind), target) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end

    state =
      if reply == :ok and state.native_ui,
        do: %{state | native_ui: NativeUI.record_opened(state.native_ui, kind, target)},
        else: state

    {:reply, reply, state}
  end

  def handle_call({:native_ui, _request}, _from, %{native_ui: nil} = state),
    do: {:reply, {:error, :inspection_off}, state}

  def handle_call({:native_ui, :describe}, _from, state),
    do: {:reply, {:ok, NativeUI.describe(state.native_ui)}, state}

  def handle_call({:native_ui, {:queue_answer, answer}}, _from, state) do
    native_ui = NativeUI.queue(state.native_ui, answer)
    {:reply, {:ok, NativeUI.describe(native_ui)}, %{state | native_ui: native_ui}}
  end

  def handle_call({:native_ui, :take_answered}, _from, state) do
    {answered, native_ui} = NativeUI.take_answered(state.native_ui)
    {:reply, {:ok, answered}, %{state | native_ui: native_ui}}
  end

  def handle_call({:frame_times, window_id, since}, _from, state),
    do: {:reply, GPUI.Native.Backend.frame_times(state.runtime, window_id, since), state}

  # Reading can wait for a frame (see `os_accessibility/2`): the reply comes from a task.
  def handle_call({:os_accessibility, window_id}, from, state) do
    runtime = state.runtime

    GPUI.Display.Support.async_reply(
      from,
      fn -> GPUI.Native.Backend.os_accessibility(runtime, window_id) end,
      fn
        {:error, "unknown_window"} -> {:error, :window_not_found}
        {:error, "os_accessibility_unsupported: " <> reason} -> {:error, {:unsupported, reason}}
        reply -> reply
      end
    )

    {:noreply, state}
  end

  # The display keeps each stream's handle, so that it lives (rather than closing when the
  # app drops its handle) until it is closed, its owner exits or the display stops; a
  # stream opened with the id of another replaces it.
  def handle_call({:open_stream, id, opts}, {caller, _tag}, state) do
    {owner, opts} = Keyword.pop(opts, :owner, caller)

    with true <- is_pid(owner) || {:error, {:invalid_owner, owner}},
         {:ok, frame} <- GPUI.Stream.frame(opts),
         {:ok, handle} <- GPUI.Native.Backend.stream_open(state.runtime, id) do
      {replaced, streams} = Map.pop(state.streams, id)
      if replaced, do: Process.demonitor(elem(replaced, 0), [:flush])
      streams = Map.put(streams, id, {Process.monitor(owner), handle})

      stream = %GPUI.Stream{
        id: id,
        module: GPUI.Display.Native.Stream,
        handle: {self(), handle},
        frame: frame
      }

      {:reply, {:ok, stream}, %{state | streams: streams}}
    else
      {:error, reason} -> {:reply, {:error, GPUI.Display.Native.Stream.reason(reason)}, state}
    end
  end

  def handle_call({:close_stream, handle}, _from, state) do
    {:ok, :ok} = GPUI.Native.Backend.stream_close(handle)

    case Enum.find(state.streams, fn {_id, {_monitor, kept}} -> kept == handle end) do
      {id, {monitor, _handle}} ->
        Process.demonitor(monitor, [:flush])
        {:reply, :ok, %{state | streams: Map.delete(state.streams, id)}}

      nil ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:observe_input, action}, _from, state) do
    reply =
      case GPUI.Native.Backend.observe_input(state.runtime, action) do
        {:ok, inputs} -> {:ok, inputs}
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:native_ui, :take_opened}, _from, state) do
    {opened, native_ui} = NativeUI.take_opened(state.native_ui)
    {:reply, {:ok, opened}, %{state | native_ui: native_ui}}
  end

  def handle_call({:native_ui, :clear_answers}, _from, state) do
    native_ui = NativeUI.clear(state.native_ui)
    {:reply, {:ok, NativeUI.describe(native_ui)}, %{state | native_ui: native_ui}}
  end

  def handle_call({:clock, {action, ms, caret}}, from, state) do
    runtime = state.runtime

    GPUI.Display.Support.async_reply(from, fn ->
      case GPUI.Native.Backend.clock(runtime, action, ms, caret) do
        {:ok, status} -> {:ok, status}
        {:error, "frame_timeout" <> _} -> {:error, :timeout}
        {:error, "gpui_command_timeout"} -> {:error, :timeout}
        {:error, "gpui_runtime_stopped"} -> {:error, :runtime_stopped}
        {:error, reason} -> {:error, reason}
      end
    end)

    {:noreply, state}
  end

  def handle_call({:set_theme, mode}, _from, state) do
    {:reply, apply_theme(state.runtime, mode, state.theme_colors), state}
  end

  # The system's text size changed (or a simulation of it started or ended).
  @impl GenServer
  def handle_info({:gpui_system_text_scale, scale}, %{follows_system: true} = state) do
    case change_ui_scale(state, scale) do
      {:ok, state} ->
        {:noreply, state}

      {:error, reason} ->
        Logger.warning("GPUI: the system text size #{scale} not applied: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  # A stream's owner exited: the stream closes.
  def handle_info({:DOWN, monitor, :process, _owner, _reason}, state) do
    case Enum.find(state.streams, fn {_id, {ref, _handle}} -> ref == monitor end) do
      {id, {_ref, handle}} ->
        GPUI.Native.Backend.stream_close(handle)
        {:noreply, %{state | streams: Map.delete(state.streams, id)}}

      nil ->
        {:noreply, state}
    end
  end

  # Also a change that arrived after the display stopped following the system's.
  def handle_info(_message, state), do: {:noreply, state}

  defp system_prompt(state, window_id, [event, mode, directory, name]) do
    case GPUI.Native.Backend.prompt_path(state.runtime, window_id, event, mode, directory, name) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A queued answer reaches the view as the system dialog's would: a native change event.
  defp deliver(state, request, value) do
    case GPUI.Native.Backend.inject_event(state.runtime, NativeUI.event(request, value)) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp async_frame_reply(from, call),
    do: GPUI.Display.Support.async_reply(from, call, &normalize_frame_reply/1)

  defp normalize_frame_reply({:ok, _window_id}), do: :ok
  defp normalize_frame_reply({:error, "unknown_window"}), do: {:error, :window_not_found}
  defp normalize_frame_reply({:error, "window_closed"}), do: {:error, :window_closed}
  defp normalize_frame_reply({:error, "gpui_command_timeout"}), do: {:error, :timeout}
  defp normalize_frame_reply({:error, "gpui_runtime_stopped"}), do: {:error, :runtime_stopped}
  defp normalize_frame_reply({:error, reason}), do: {:error, reason}

  defp native_compiled do
    if GPUI.Native.available?() do
      :ok
    else
      {:error,
       {:native_not_compiled,
        "set `config :gpui_native, build_native: true` outside renderer-independent test environments"}}
    end
  end

  defp initialize_identity(nil), do: :ok

  defp initialize_identity(%GPUI.Application.Identity{id: id, name: name}) do
    case GPUI.Native.Backend.set_app_identity(id, name) do
      {:ok, _value} ->
        :ok

      {:error, "application_identity_conflict"} ->
        {:error, {:application_identity_conflict, %{id: id, name: name}}}

      {:error, reason} ->
        {:error, {:application_identity_failed, reason}}
    end
  end

  # The icon is cosmetic: one that can't be found or decoded is a warning, and the
  # windows keep the platform's icon.
  defp initialize_icon(nil, _application), do: :ok
  defp initialize_icon(_identity, nil), do: :ok

  defp initialize_icon(%GPUI.Application.Identity{icon: icon}, application) do
    with {:ok, files} <- GPUI.Application.Icon.files(icon, application),
         {:ok, small_path} <- small_icon_file(icon, application),
         {:ok, _value} <- GPUI.Native.Backend.set_app_icon(files, small_path) do
      :ok
    else
      :none ->
        :ok

      {:error, reason} ->
        Logger.warning("GPUI: the application icon was not applied: #{inspect(reason)}")
        :ok
    end
  end

  defp small_icon_file(icon, application) do
    case GPUI.Application.Icon.small_file(icon, application) do
      {:ok, path} -> {:ok, path}
      :none -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  # Without a theme or colours the process keeps the theme it has.
  defp initialize_theme(runtime, nil, colors) do
    if ThemeColors.none?(colors), do: :ok, else: apply_theme(runtime, :light, colors)
  end

  defp initialize_theme(runtime, mode, colors) when mode in [:light, :dark],
    do: apply_theme(runtime, mode, colors)

  defp initialize_theme(_runtime, mode, _colors), do: {:error, {:invalid_theme, mode}}

  defp apply_theme(runtime, mode, colors) do
    %{colors: colors, overlay_opacity: opacity} = Map.fetch!(colors, mode)

    case GPUI.Native.Backend.set_theme(runtime, mode, colors, opacity) do
      {:ok, ^mode} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp initialize_ui_scale(runtime, scale) do
    state = %{ui_scale: 1.0, follows_system: false, ui_scale_events: []}

    case scale do
      nil ->
        {:ok, state}

      :system ->
        with {:ok, scale} <- follow_system_text_scale(),
             :ok <- apply_ui_scale(runtime, scale),
             do: {:ok, %{state | ui_scale: scale, follows_system: true}}

      scale when is_number(scale) and scale > 0 ->
        with :ok <- apply_ui_scale(runtime, scale), do: {:ok, %{state | ui_scale: scale / 1}}

      scale ->
        {:error, {:invalid_ui_scale, scale}}
    end
  end

  # The system's text size from now on: this process is sent `{:gpui_system_text_scale,
  # scale}` whenever it changes (`handle_info/2`).
  defp follow_system_text_scale do
    case GPUI.Native.Backend.text_scale("follow", 0.0) do
      {:ok, {scale, _simulated}} -> {:ok, scale}
      {:error, reason} -> {:error, {:invalid_ui_scale, reason}}
    end
  end

  defp set_ui_scale_state(state, :system) do
    with {:ok, scale} <- follow_system_text_scale(),
         do: change_ui_scale(%{state | follows_system: true}, scale)
  end

  defp set_ui_scale_state(state, scale) do
    if state.follows_system, do: GPUI.Native.Backend.text_scale("unfollow", 0.0)
    change_ui_scale(%{state | follows_system: false}, scale)
  end

  # The windows' trees were read at the old scale: they are sent again to take the new one,
  # and each window's root view hears of it at the next drain.
  defp change_ui_scale(%{ui_scale: current} = state, scale) when current == scale,
    do: {:ok, state}

  defp change_ui_scale(state, scale) do
    with :ok <- apply_ui_scale(state.runtime, scale),
         {:ok, state} <- resync(%{state | ui_scale: scale / 1}) do
      events =
        for window_id <- Map.keys(state.windows),
            do: %{type: :ui_scale, window_id: window_id, value: scale / 1}

      {:ok, %{state | ui_scale_events: state.ui_scale_events ++ events}}
    end
  end

  defp environment_request(state, :ui_scale), do: {:ok, ui_scale_status(state), state}

  defp environment_request(state, {:ui_scale, :system}),
    do: set_environment_ui_scale(state, :system)

  defp environment_request(state, {:ui_scale, scale}) when is_number(scale) and scale > 0,
    do: set_environment_ui_scale(state, scale)

  defp environment_request(state, :text_scale), do: text_scale(state, "read", 0.0)

  defp environment_request(state, {:text_scale, :system}),
    do: text_scale(state, "simulate", 0.0)

  defp environment_request(state, {:text_scale, scale}) when is_number(scale) and scale > 0,
    do: text_scale(state, "simulate", scale / 1)

  defp environment_request(state, :appearance), do: appearance(state, "")

  defp environment_request(state, {:appearance, mode}) when mode in [:light, :dark, :system],
    do: appearance(state, Atom.to_string(mode))

  defp environment_request(state, {:clipboard, :get}), do: clipboard(state, "read", "")
  defp environment_request(state, {:clipboard, :clear}), do: clipboard(state, "clear", "")

  defp environment_request(state, {:clipboard, {:set, text}}) when is_binary(text),
    do: clipboard(state, "write", text)

  defp environment_request(_state, request), do: {:error, {:invalid_request, request}}

  defp set_environment_ui_scale(state, scale) do
    with {:ok, state} <- set_ui_scale_state(state, scale),
         do: {:ok, ui_scale_status(state), state}
  end

  defp ui_scale_status(state), do: %{ui_scale: state.ui_scale, system: state.follows_system}

  # A simulated change reaches the followers, this display among them, as a message
  # (`handle_info/2`) handled after this reply.
  defp text_scale(state, action, scale) do
    case GPUI.Native.Backend.text_scale(action, scale) do
      {:ok, {scale, simulated}} -> {:ok, %{text_scale: scale, simulated: simulated}, state}
      {:error, reason} -> {:error, reason}
    end
  end

  defp appearance(state, mode) do
    case GPUI.Native.Backend.appearance(state.runtime, mode) do
      {:ok, {name, simulated}} ->
        {:ok, %{appearance: String.to_existing_atom(name), simulated: simulated}, state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp clipboard(state, action, text) do
    case GPUI.Native.Backend.clipboard(state.runtime, action, text) do
      {:ok, text} -> {:ok, %{text: text}, state}
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_ui_scale(runtime, scale) do
    case GPUI.Native.Backend.set_ui_scale(runtime, scale / 1) do
      {:ok, _scale} -> :ok
      {:error, reason} -> {:error, {:invalid_ui_scale, reason}}
    end
  end

  defp resync(%{snapshot: nil} = state), do: {:ok, state}

  defp resync(%{snapshot: snapshot} = state),
    do: sync_windows(state, Enum.filter(snapshot.windows, &Map.has_key?(state.windows, &1.id)))

  defp forget_closed_windows(state, events) do
    closed_ids =
      for %{type: :window_closed, window_id: window_id} <- events,
          into: MapSet.new(),
          do: window_id

    closed = MapSet.to_list(closed_ids)
    %{state | windows: Map.drop(state.windows, closed), trees: Map.drop(state.trees, closed)}
  end

  defp sync_snapshot(state, %{windows: windows, resources: resources}) do
    case sync_resources(state, resources) do
      {:ok, state} -> sync_windows(state, windows)
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_resources(state, resources) do
    removed_ids = Map.keys(state.resources) -- Map.keys(resources)

    with :ok <- each_ok(removed_ids, &drop_resource(state.runtime, &1)),
         :ok <-
           each_ok(
             changed_resources(state.resources, resources),
             &put_resource(state.runtime, &1)
           ) do
      {:ok, %{state | resources: resources}}
    end
  end

  defp changed_resources(previous, resources) do
    Enum.reject(resources, fn {id, resource} -> Map.get(previous, id) == resource end)
  end

  defp put_resource(runtime, {id, resource}) do
    case GPUI.Native.Backend.put_resource(runtime, to_string(id), resource) do
      {:ok, _id} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp drop_resource(runtime, id) do
    case GPUI.Native.Backend.drop_resource(runtime, to_string(id)) do
      {:ok, _id} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_windows(state, windows) do
    desired = Map.new(windows, &{&1.id, {window_open_config(&1), &1}})
    removed = Map.keys(state.windows) -- Map.keys(desired)

    with :ok <- each_ok(removed, &close_window(state.runtime, &1)),
         {:ok, trees} <- sync_each(state, desired) do
      windows = Map.new(desired, fn {id, {config, _window}} -> {id, config} end)
      {:ok, %{state | windows: windows, trees: trees}}
    end
  end

  defp sync_each(state, desired) do
    trees = Map.take(state.trees, Map.keys(desired))
    limit = if state.inspected, do: @kept_trees, else: 1

    Enum.reduce_while(desired, {:ok, trees}, fn {id, {config, window}}, {:ok, trees} ->
      case sync_window(state, window, config) do
        {:ok, how, generation} ->
          {:cont, {:ok, keep_tree(trees, id, {how, generation, window}, limit)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # The window's tree of `generation`, with at most `limit` kept: a window that opened
  # starts its list again (its generations do).
  defp keep_tree(trees, id, {how, generation, window}, limit) do
    tree = {generation, get_in(window, [:root, :tree])}
    kept = if how == :opened, do: [], else: Map.get(trees, id, [])
    Map.put(trees, id, Enum.take([tree | kept], limit))
  end

  defp drawn_tree(state, window_id, generation) do
    Enum.find_value(Map.get(state.trees, window_id, []), fn {kept, tree} ->
      if kept == generation, do: tree
    end)
  end

  defp forget_trees_before(state, window_id, generation) do
    case Map.fetch(state.trees, window_id) do
      {:ok, kept} ->
        kept = Enum.filter(kept, fn {kept, _tree} -> kept >= generation end)
        %{state | trees: Map.put(state.trees, window_id, kept)}

      :error ->
        state
    end
  end

  defp close_window(runtime, window_id) do
    case GPUI.Native.Backend.close_window(runtime, window_id) do
      {:ok, ^window_id} -> :ok
      {:error, "unknown_window"} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_window(state, %{id: id} = window, config) do
    case Map.fetch(state.windows, id) do
      {:ok, ^config} ->
        update_or_reopen_window(state.runtime, window)

      {:ok, _changed_config} ->
        with :ok <- close_window(state.runtime, id), do: open_window(state.runtime, window)

      :error ->
        open_window(state.runtime, window)
    end
  end

  defp window_open_config(window) do
    Map.take(window, [
      :title,
      :size,
      :min_size,
      :resizable,
      :chrome,
      :lifecycle,
      :commands,
      :release_focus
    ])
  end

  defp update_or_reopen_window(runtime, %{id: id} = window) do
    case GPUI.Native.Backend.update_window(runtime, id, get_in(window, [:root, :tree])) do
      {:ok, generation} -> {:ok, :updated, generation}
      {:error, "unknown_window"} -> open_window(runtime, window)
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_window(runtime, window) do
    case GPUI.Native.Backend.open_window(runtime, window) do
      {:ok, generation} -> {:ok, :opened, generation}
      {:error, reason} -> {:error, reason}
    end
  end

  defp each_ok(values, fun) do
    Enum.reduce_while(values, :ok, fn value, :ok ->
      case fun.(value) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
