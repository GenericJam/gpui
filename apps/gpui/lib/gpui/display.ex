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
  paint `order`, `features`, `role`, `label`, `text`, `focused`, a text input's `value`,
  and the `clip` (`[x, y, width, height]`) its clipping and scrolling ancestors impose.
  """
  @callback inspect_layout(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}

  @doc """
  Dispatches real pointer or key input into a window, as its platform would, for
  `GPUI.Inspector`. `input` has `kind` (`"move"`, `"down"`, `"up"`, `"scroll"`, `"key"`,
  `"text"`), `x`, `y`, and optionally `button`, `modifiers`, `key`, `delta_x`, `delta_y`,
  `clicks` (a press's click count). Window-system kinds: `"resize"` (`x`, `y` are the new
  content width and height), `"activate"`, `"focus"` (`key` is the element id) and `"blur"`.
  """
  @callback inject_input(GenServer.server(), pos_integer(), map()) :: :ok | {:error, term()}

  @doc """
  A window's `platform`, screen bounds (`x`, `y`, `width`, `height` in points), `scale` and
  `focused`, for `GPUI.Inspector`.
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
  The application's native UI while inspection is on, for `GPUI.Inspector`
  (`GPUI.Inspector.NativeUI`): `:describe` returns `%{menus:, queued:, opened:}`;
  `{:queue_answer, paths | :cancel}` queues the answer to the next file prompt and
  `:clear_answers` drops the queued ones; both return the same description.
  `:take_opened` returns the URLs and paths the app opened (`opened` entries) and forgets
  them.
  """
  @callback native_ui(
              GenServer.server(),
              :describe
              | :clear_answers
              | :take_opened
              | {:queue_answer, [String.t()] | :cancel}
            ) ::
              {:ok, map()} | {:error, term()}

  @optional_callbacks await_frame: 3,
                      frame_token: 2,
                      await_frame_after: 4,
                      presentation_capabilities: 1,
                      inspect_layout: 2,
                      inject_input: 3,
                      inspect_window: 2,
                      capture_window: 3,
                      native_ui: 2
end
