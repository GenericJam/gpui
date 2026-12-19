defmodule GPUI.Display do
  @moduledoc """
  Behaviour for displays that present GPUI snapshots and return input events.

  Displays own renderer-specific lifecycle and resources while application
  sessions remain renderer-independent. Implementations provide process startup,
  snapshot synchronization, event draining, and deterministic event injection.
  Frame barriers and presentation capabilities are optional.

  Framework runtimes invoke this contract through an internal support layer that
  validates callback results and turns callback failures into structured errors.
  """

  @type snapshot :: GPUI.Snapshot.t()
  @type event :: GPUI.Event.payload()

  @callback start_link(keyword()) :: GenServer.on_start()
  @callback sync(GenServer.server(), snapshot()) :: :ok | {:error, term()}
  @callback drain_events(GenServer.server()) :: {:ok, [event()]} | {:error, term()}
  @callback inject_event(GenServer.server(), map()) :: {:ok, term()} | {:error, term()}
  @callback await_frame(GenServer.server(), pos_integer(), pos_integer()) ::
              :ok | {:error, term()}
  @callback frame_token(GenServer.server(), pos_integer()) ::
              {:ok, non_neg_integer()} | {:error, term()}
  @callback await_frame_after(
              GenServer.server(),
              pos_integer(),
              non_neg_integer(),
              pos_integer()
            ) :: :ok | {:error, term()}

  @callback presentation_capabilities(GenServer.server()) ::
              {:ok, [GPUI.Schema.Extension.Support.t()]} | {:error, term()}

  @doc """
  The last complete frame's layout of a window's identified elements, for
  `GPUI.Inspector`: `%{window_id:, frame:, width:, height:, newly_enabled:, elements: [...]}`
  with each element's `id`, `index`, `tag`, `x`, `y`, `width`, `height` (window points),
  paint `order`, `features`, `role`, `label`, `text` (a text run's whole string, with
  `truncated: true` when it is drawn cut short), `focused`, a text input's `value`,
  and the `clip` (`[x, y, width, height]`) its clipping and scrolling ancestors impose;
  optionally, for the accessibility checks, a text run's `color` (`[r, g, b, a]`, sRGB
  0..1), `font_size` and `font_weight`, a container's own `background` (a color, or `[]`
  when it is no single color), and the layout's `focus` (whether anything in the window
  has keyboard focus, an element it lists or not); for state styles, a container's
  `interaction`: which of `"hover"`, `"active"`, `"focus"`, `"focus-visible"` and
  `"focus-within"` hold now (`GPUI.StateStyle`). A display that knows which tree the
  frame drew adds it as `tree` (nil when it no longer keeps it) with its `generation`:
  `GPUI.Inspector` then pairs the layout with exactly that tree; without them it reads
  the window's tree before and after and uses the layout only when it held still.
  """
  @callback inspect_layout(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}

  @doc """
  Dispatches real pointer or key input into a window, as its platform would, for
  `GPUI.Inspector`. `input` has `kind` (`"move"`, `"down"`, `"up"`, `"scroll"`, `"key"`,
  `"text"`), `x`, `y`, and optionally `button`, `modifiers`, `key`, `delta_x`, `delta_y`,
  `clicks` (a press's click count). Window-system kinds: `"resize"` (`x`, `y` are the new
  content width and height), `"activate"`, `"focus"` (`key` is the element id) and `"blur"`.
  `"reveal"` scrolls a list that renders only the items in view (`GPUI.UI.virtual_list/1`
  and the like, and a `GPUI.UI.sidebar/1`, whose items are its groups; `key` is its id)
  to its item number `clicks` (from 0, among its items).
  A file drag from outside the app, as the operating system delivers one: `"file_enter"`
  (at `x`, `y`, carrying `paths`), `"file_move"`, then `"file_drop"` (released) or
  `"file_exit"` (left without dropping). A step of a trackpad pinch: `"pinch"` at `x`, `y`
  with `key` its phase (`"start"`, `"move"`, `"end"`, `"cancel"`) and `delta_x` its
  magnification (0.1 enlarges by a tenth). A key held down, as the keyboard sends one:
  `"key_down"` (`key` goes down, not released), `"key_repeat"` (an auto-repeated key down
  of the held key) and `"key_up"` (released).
  """
  @callback inject_input(GenServer.server(), pos_integer(), map()) :: :ok | {:error, term()}

  @doc """
  A window's `platform`, screen bounds (`x`, `y`, `width`, `height` in points), `scale` and
  `focused`, for `GPUI.Inspector`; `content_width` and `content_height` (window points),
  when given, are the size of its content now.
  """
  @callback inspect_window(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}

  @doc """
  A window's pixels as PNG, for `GPUI.Inspector`: `%{png: binary, width:, height:, scale:}`
  (`width`/`height` in pixels). The display renders the window's last frame itself, so the
  window may be covered or off screen. `opts[:rect]` (`{x, y, width, height}` in window
  points) crops to that part of the window.
  """
  @callback capture_window(GenServer.server(), pos_integer(), keyword()) ::
              {:ok, %{png: binary(), width: pos_integer(), height: pos_integer(), scale: float()}}
              | {:error, term()}

  @doc """
  Whether `c:capture_window/3` can work here, for `GPUI.Inspector`'s `capabilities`: `:ok`,
  or `{:error, reason}` saying why not (a build without capture, a platform whose windows
  don't render). A display without it is taken to capture whenever it has
  `c:capture_window/3`.
  """
  @callback capture_support(GenServer.server()) :: :ok | {:error, String.t()}

  @doc """
  The application's native UI while inspection is on, for `GPUI.Inspector`
  (`GPUI.Inspector.NativeUI`): `:describe` returns `%{menus:, queued:, opened:}`;
  `{:queue_answer, paths | :cancel}` queues the answer to the next file prompt and
  `:clear_answers` drops the queued ones; both return the same description.
  `:take_opened` returns the URLs and paths the app opened (`opened` entries) and forgets
  them; `:take_answered` likewise returns how a person answered system file dialogs
  (`%{window_id:, event:, value: paths | nil}`).
  """
  @callback native_ui(
              GenServer.server(),
              :describe
              | :clear_answers
              | :take_opened
              | :take_answered
              | {:queue_answer, [String.t()] | :cancel}
            ) ::
              {:ok, map()} | {:error, term()}

  @typedoc "A request to the animation clock (see `c:clock/2`)."
  @type clock_request ::
          :status
          | {:pause | :resume | :finish, :hide | :initial}
          | {:advance, non_neg_integer(), :hide | :initial}

  @doc """
  The animation clock, for `GPUI.Inspector.clock/3`: `{:pause, caret}` stops animation
  time, `{:advance, ms, caret}` moves stopped time forward, `{:finish, caret}` stops it
  with every finite animation at its end and every repeating one at its start,
  `{:resume, caret}` lets it run again from where it stopped, `:status` reads it.
  `caret` is `:hide` (text carets not drawn) or `:initial` (drawn steadily while
  stopped, blinking while running). Except for `:status`, it returns after every window
  has drawn a frame at the new time, with `%{state: "running" | "paused" | "finished",
  now_ms:, caret: "hide" | "initial"}`.
  """
  @callback clock(GenServer.server(), clock_request()) :: {:ok, map()} | {:error, term()}

  @typedoc "A request about the app's environment (see `c:environment/2`)."
  @type environment_request ::
          :ui_scale
          | {:ui_scale, number() | :system}
          | :text_scale
          | {:text_scale, number() | :system}
          | :appearance
          | {:appearance, :light | :dark | :system}
          | {:clipboard, :get | :clear | {:set, String.t()}}

  @doc """
  The app's environment, for `GPUI.Inspector`: its UI scale (`%{ui_scale:, system:}`,
  `system: true` while it follows the system's text size), the system's text size
  (`%{text_scale:, simulated:}`; a number simulates a change of the setting, `:system`
  ends the simulation), the light or dark appearance its windows report
  (`%{appearance:, simulated:}`; `:light` or `:dark` simulates it, `:system` follows the
  system's again) and its clipboard (`%{text: text | nil}`). Simulations reach the app as
  the real changes do; they never change the operating system's settings.
  """
  @callback environment(GenServer.server(), environment_request()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  A window's recent frames, for `GPUI.Inspector.perf/2`: those drawn after the first
  `since` it drew, as `%{frames:, durations_ms:, dropped:, resident_bytes:}`: how many
  frames it has drawn in all, each later frame's build-and-paint time in milliseconds
  (oldest first; `dropped` counts later frames no longer kept), and the process's resident
  memory in bytes (`nil` where unknown).
  """
  @callback frame_times(GenServer.server(), pos_integer(), non_neg_integer()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Real platform input the display's windows received, for `GPUI.Inspector.record_start/2`:
  `:start` forgets what was observed and starts observing, `:drain` returns what was
  observed since the last call, `:stop` returns it and stops. Each input is a map with
  `window_id`, `kind` (`"down"`, `"up"`, `"scroll"`, `"pinch"`, `"key"`, `"key_up"`,
  `"file_enter"`, `"file_drop"`, `"file_exit"`), window point `x`/`y`, `button`, `clicks`,
  `modifiers` (`"ctrl"`, `"alt"`, `"shift"`, `"cmd"`, `"fn"`), `key` (a key down's or a
  released key's; a pinch's phase: `"start"`, `"move"`, `"end"`, `"cancel"`) and the
  `text` it types, `held` (`true` for the key downs a key held down repeats, not the
  press that put it down), scroll distance `dx`/`dy` (positive moves the content down; a
  pinch's magnification in `dx`), `paths`, the layout `frame` the window showed and
  `value`, the text of the focused text field before the input was handled (nil: none,
  or unknown). Simulated input (`inject_input/3`) is not observed.
  """
  @callback observe_input(GenServer.server(), :start | :drain | :stop) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Opens streamed image resource `id` (`GPUI.Runtime.stream_resource/3`): a `GPUI.Stream`
  whose frames the display shows in every `img` referencing the id, pushed through the
  stream's `module` (a `GPUI.Stream` implementation) rather than through the display
  process. `opts` are the frames' default layout (`GPUI.Stream.push/3`) and `:owner`, the
  pid whose exit closes the stream.
  """
  @callback open_stream(GenServer.server(), String.t(), keyword()) ::
              {:ok, GPUI.Stream.t()} | {:error, term()}

  @doc """
  Has screen readers announce `text` once in window `window_id`, with `politeness`
  `:polite` (after what they are saying) or `:assertive` (interrupting it)
  (`GPUI.Runtime.announce/4`).
  """
  @callback announce(GenServer.server(), pos_integer(), String.t(), :polite | :assertive) ::
              :ok | {:error, term()}

  @doc """
  A window as the operating system's accessibility API shows it to screen readers, for
  `GPUI.Inspector.os_a11y/2`: `%{platform:, api:, foreground:, nodes: [...]}`, the
  platform's own description of each element in tree order, each with its `parent`'s
  position (`GPUI.Inspector.OSA11y` reads it). `{:error, {:unsupported, reason}}` where
  the platform's API isn't read.
  """
  @callback os_accessibility(GenServer.server(), pos_integer()) ::
              {:ok, map()} | {:error, term()}

  @optional_callbacks await_frame: 3,
                      frame_token: 2,
                      await_frame_after: 4,
                      presentation_capabilities: 1,
                      inspect_layout: 2,
                      inject_input: 3,
                      inspect_window: 2,
                      capture_window: 3,
                      capture_support: 1,
                      native_ui: 2,
                      clock: 2,
                      environment: 2,
                      frame_times: 3,
                      observe_input: 2,
                      open_stream: 3,
                      announce: 4,
                      os_accessibility: 2
end
