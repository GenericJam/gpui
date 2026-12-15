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
  with each element's `id`, `tag`, `x`, `y`, `width`, `height` (window points), paint
  `order`, `features`, `role` and `label`.
  """
  @callback inspect_layout(GenServer.server(), pos_integer()) :: {:ok, map()} | {:error, term()}

  @doc """
  Dispatches real pointer or key input into a window, as its platform would, for
  `GPUI.Inspector`. `input` has `kind` (`"move"`, `"down"`, `"up"`, `"scroll"`, `"key"`),
  `x`, `y`, and optionally `button`, `modifiers`, `key`, `delta_x`, `delta_y`.
  """
  @callback inject_input(GenServer.server(), pos_integer(), map()) :: :ok | {:error, term()}

  @doc """
  A window's `platform`, screen bounds (`x`, `y`, `width`, `height` in points), `scale` and
  `focused`, for `GPUI.Inspector`: `%{window: info, captured: path | nil, capture_error:}`.
  With a non-empty `capture` path the display writes the window's pixels there when it can.
  """
  @callback inspect_window(GenServer.server(), pos_integer(), String.t()) ::
              {:ok, map()} | {:error, term()}

  @optional_callbacks await_frame: 3,
                      frame_token: 2,
                      await_frame_after: 4,
                      presentation_capabilities: 1,
                      inspect_layout: 2,
                      inject_input: 3,
                      inspect_window: 3
end
