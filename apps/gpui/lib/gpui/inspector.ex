defmodule GPUI.Inspector do
  @moduledoc """
  Inspects and drives a running GPUI application the way a person would: where every
  identified element is on screen, what is under a point, and real pointer and key input
  dispatched into the window (hit testing, drag thresholds and drop targets included),
  independent of which window has focus.

  Every function takes a `GPUI.Runtime` (`runtimes/0` lists this node's) and options:

    * `:window` - a window id; the first window by default.

  Positions are window points from the content's top-left, the space the display lays
  out in. A *target* is an element `id`, an accessibility label, or `{x, y}`.

  Layout comes from the display (`GPUI.Display.inspect_layout/2`; the native display
  records it once anything asks), so a renderer-independent test display has a tree and
  assigns but no layout or input. Outside the running app, `GPUI_INSPECT=1` starts a local
  endpoint for `mix gpui.inspect` (see `GPUI.Inspector.Server`).

      runtime = hd(GPUI.Inspector.runtimes())
      GPUI.Inspector.find(runtime, "inbox-page")
      GPUI.Inspector.drag(runtime, "grip-doc-1-page-a", "row-doc-1-2")
      #=> %{outcome: "dropped on row-doc-1-2 (after)", events: [...], ...}
  """

  alias GPUI.Runtime

  @settle_ms 60
  @layout_attempts 20

  @typedoc "An element id, an accessibility label, or a window point."
  @type target :: String.t() | {number(), number()}

  @doc "The `GPUI.Runtime` processes running on this node."
  @spec runtimes() :: [pid()]
  def runtimes do
    for pid <- Process.list(),
        match?({GPUI.Runtime, :init, 1}, initial_call(pid)),
        do: pid
  end

  defp initial_call(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> Keyword.get(dictionary, :"$initial_call")
      nil -> nil
    end
  end

  @doc "The runtime's windows: `id`, `title` and `size`."
  @spec windows(GenServer.server()) :: [map()]
  def windows(runtime) do
    for window <- snapshot!(runtime).windows,
        do: %{id: window.id, title: window[:title], size: size(window[:size])}
  end

  defp size({w, h}), do: [w, h]
  defp size(other), do: other

  @doc """
  The window's identified elements as laid out in the last complete frame: `id`, `tag`,
  `x`, `y`, `width`, `height`, paint `order` (later is drawn over earlier), `features`
  (`click`, `drag_source`, `drop_target`, `pointer`, `focus`, `scroll`), `role`, `label`.
  """
  @spec layout(GenServer.server(), keyword()) :: map()
  def layout(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    fresh_layout(runtime, window_id, @layout_attempts)
  end

  defp fresh_layout(runtime, window_id, attempts) do
    case Runtime.inspect_layout(runtime, window_id) do
      {:ok, %{frame: frame, newly_enabled: false} = layout} when frame > 0 ->
        Map.drop(layout, [:newly_enabled])

      {:ok, _not_yet} when attempts > 0 ->
        # Recording was just turned on, or no frame has been drawn since: draw one.
        _ = Runtime.request_frame(runtime)
        _ = Runtime.await_frame(runtime, window_id)
        Process.sleep(16)
        fresh_layout(runtime, window_id, attempts - 1)

      {:ok, layout} ->
        Map.drop(layout, [:newly_enabled])

      {:error, :unsupported} ->
        raise ArgumentError, "this display has no layout to inspect (not GPUI.Display.Native)"

      {:error, reason} ->
        raise ArgumentError, "layout unavailable: #{inspect(reason)}"
    end
  end

  @doc """
  The window's rendered tree, each node with its `tag`, `id`, `text`, `label`, `events`
  (`phx-*` names and values), `drag_id` and, when laid out, `bounds` and `features`.
  Without `all: true`, nodes carrying none of those are left out and their children
  take their place.
  """
  @spec tree(GenServer.server(), keyword()) :: map() | [map()]
  def tree(runtime, opts \\ []) do
    window = window(runtime, opts)
    by_id = layout_by_id(runtime, window.id)
    nodes = node(window.root.tree, by_id, Keyword.get(opts, :all, false))

    case nodes do
      [root] -> root
      many -> many
    end
  end

  defp layout_by_id(runtime, window_id) do
    layout(runtime, window: window_id).elements |> Map.new(&{&1.id, &1})
  rescue
    ArgumentError -> %{}
  end

  defp node(%{type: type, attrs: attrs, children: children}, by_id, all?) do
    children = Enum.flat_map(children, &node(&1, by_id, all?))
    {texts, elements} = Enum.split_with(children, &is_binary/1)
    id = attrs[:id]
    laid_out = id && by_id[id]

    events =
      for {key, value} <- attrs,
          name = Atom.to_string(key),
          String.starts_with?(name, "phx-"),
          into: %{},
          do: {String.replace_prefix(name, "phx-", ""), value}

    node =
      %{
        tag: type,
        id: id,
        text: if(texts == [], do: nil, else: Enum.join(texts, " ")),
        label: attrs[:accessibility_label] || attrs[:label],
        events: if(events == %{}, do: nil, else: events),
        drag_id: attrs[:drag_id],
        bounds: laid_out && Map.take(laid_out, [:x, :y, :width, :height]),
        features: laid_out && laid_out.features,
        class: if(all?, do: attrs[:class]),
        children: elements
      }
      |> Map.reject(fn {_key, value} -> value in [nil, []] end)

    keep? = all? or Enum.any?([:id, :text, :label, :events, :drag_id], &Map.has_key?(node, &1))
    if keep?, do: [node], else: elements
  end

  defp node(text, _by_id, _all?) when is_binary(text), do: [text]
  defp node(value, _by_id, _all?) when is_number(value) or is_atom(value), do: [to_string(value)]
  defp node(_other, _by_id, _all?), do: []

  @doc """
  Laid-out elements whose id or accessibility label is `query`, or contains it
  (case-insensitive), in paint order.
  """
  @spec find(GenServer.server(), String.t(), keyword()) :: [map()]
  def find(runtime, query, opts \\ []) when is_binary(query) do
    needle = String.downcase(query)

    for element <- layout(runtime, opts).elements,
        haystack = String.downcase("#{element.id} #{element.label}"),
        String.contains?(haystack, needle),
        do: element
  end

  @doc """
  What is under a point: `stack` (every laid-out element containing it, topmost first),
  `top`, and per feature the topmost element that handles it (`click`, `drag_source`,
  `drop_target`, ...): the one a press, drag or drop there reaches.
  """
  @spec at(GenServer.server(), {number(), number()}, keyword()) :: map()
  def at(runtime, {x, y}, opts \\ []) do
    hit(layout(runtime, opts).elements, {x, y})
  end

  defp hit(elements, {x, y}) do
    stack =
      elements
      |> Enum.filter(&(x >= &1.x and x < &1.x + &1.width and y >= &1.y and y < &1.y + &1.height))
      |> Enum.sort_by(& &1.order, :desc)

    handlers =
      for feature <- ~w(click drag_source drop_target pointer focus scroll),
          element = Enum.find(stack, &(feature in &1.features)),
          into: %{},
          do: {feature, element.id}

    %{
      point: [x, y],
      top: List.first(stack) && List.first(stack).id,
      handlers: handlers,
      stack: Enum.map(stack, &Map.take(&1, [:id, :tag, :features, :label]))
    }
  end

  @doc """
  Moves the pointer to `target` and clicks there (press and release). Returns the point,
  what was under it, and the events the application handled.
  """
  @spec click(GenServer.server(), target(), keyword()) :: map()
  def click(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    elements = layout(runtime, window: window_id).elements
    point = resolve!(elements, target)
    modifiers = Keyword.get(opts, :modifiers, [])

    events =
      observe(runtime, window_id, fn ->
        input!(runtime, window_id, :move, point)
        input!(runtime, window_id, :down, point, button: "left", modifiers: modifiers)
        input!(runtime, window_id, :up, point, button: "left", modifiers: modifiers)
      end)

    %{point: Tuple.to_list(point), hit: hit(elements, point), events: events}
  end

  @doc """
  Presses at `from`, moves to `to` in `:steps` moves (default 12, a frame apart) and
  releases. Returns the events handled and an `outcome`: where it dropped, or why not
  (no drag source under the press, or the release over no drop target).
  """
  @spec drag(GenServer.server(), target(), target(), keyword()) :: map()
  def drag(runtime, from, to, opts \\ []) do
    window_id = window_id(runtime, opts)
    elements = layout(runtime, window: window_id).elements
    {x0, y0} = start = resolve!(elements, from)
    {x1, y1} = finish = resolve!(elements, to)
    steps = max(Keyword.get(opts, :steps, 12), 1)

    events =
      observe(runtime, window_id, fn ->
        input!(runtime, window_id, :move, start)
        input!(runtime, window_id, :down, start, button: "left")

        for step <- 1..steps do
          point = {x0 + (x1 - x0) * step / steps, y0 + (y1 - y0) * step / steps}
          input!(runtime, window_id, :move, point, button: "left")
          settle(runtime, window_id, 16)
        end

        input!(runtime, window_id, :up, finish, button: "left")
      end)

    start_hit = hit(elements, start)
    end_hit = hit(layout(runtime, window: window_id).elements, finish)

    %{
      from: Tuple.to_list(start),
      to: Tuple.to_list(finish),
      outcome: drag_outcome(events, start_hit, end_hit),
      start_hit: start_hit,
      end_hit: end_hit,
      events: events
    }
  end

  defp drag_outcome(events, start_hit, end_hit) do
    started = Enum.find(events, &(&1[:type] == :item_drag_start))
    dropped = Enum.find(events, &(&1[:type] == :item_drop))
    over = events |> Enum.filter(&(&1[:type] == :item_drag_over)) |> List.last()

    cond do
      dropped ->
        [_drag, target, side] = dropped.value
        "dropped on #{target} (#{side})"

      started && over ->
        [_drag, target, side] = over.value

        "ended without a drop: last over #{target} (#{side}), released over " <>
          describe_release(end_hit)

      started ->
        "ended without a drop: never over a drop target; released over " <>
          describe_release(end_hit)

      source = start_hit.handlers["drag_source"] ->
        "no drag started from #{source} (no item_drag_start event)"

      true ->
        "no drag started: nothing under the press is a drag source (top: #{start_hit.top || "none"})"
    end
  end

  defp describe_release(%{handlers: %{"drop_target" => target}}), do: "drop target #{target}"
  defp describe_release(%{top: nil}), do: "no identified element"
  defp describe_release(%{top: top}), do: "#{top}, which is no drop target"

  @doc "Moves the pointer to `target` (hover)."
  @spec move(GenServer.server(), target(), keyword()) :: map()
  def move(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    elements = layout(runtime, window: window_id).elements
    point = resolve!(elements, target)
    events = observe(runtime, window_id, fn -> input!(runtime, window_id, :move, point) end)
    %{point: Tuple.to_list(point), hit: hit(elements, point), events: events}
  end

  @doc "Scrolls by `{dx, dy}` points with the pointer over `target` (positive `dy` scrolls down)."
  @spec scroll(GenServer.server(), target(), {number(), number()}, keyword()) :: map()
  def scroll(runtime, target, {dx, dy}, opts \\ []) do
    window_id = window_id(runtime, opts)
    point = resolve!(layout(runtime, window: window_id).elements, target)

    events =
      observe(runtime, window_id, fn ->
        input!(runtime, window_id, :move, point)
        input!(runtime, window_id, :scroll, point, delta_x: -dx, delta_y: -dy)
      end)

    %{point: Tuple.to_list(point), events: events}
  end

  @doc ~S|Presses a keystroke (`"enter"`, `"down"`, `"shift-tab"`, `"ctrl-s"`, `"cmd-s"`) in the window.|
  @spec key(GenServer.server(), String.t(), keyword()) :: map()
  def key(runtime, keystroke, opts \\ []) when is_binary(keystroke) do
    window_id = window_id(runtime, opts)

    events =
      observe(runtime, window_id, fn ->
        input!(runtime, window_id, :key, {0, 0}, key: keystroke)
      end)

    %{key: keystroke, events: events}
  end

  @doc "The last `limit` events the application handled (newest last)."
  @spec events(GenServer.server(), pos_integer()) :: [map()]
  def events(runtime, limit \\ 50), do: runtime |> Runtime.events() |> Enum.take(-limit)

  @doc "The window's root view assigns."
  @spec assigns(GenServer.server(), keyword()) :: map()
  def assigns(runtime, opts \\ []), do: window(runtime, opts).root.assigns

  ## Helpers

  defp snapshot!(runtime) do
    case Runtime.snapshot(runtime) do
      {:ok, snapshot} -> snapshot
      {:error, reason} -> raise ArgumentError, "no snapshot: #{inspect(reason)}"
    end
  end

  defp window(runtime, opts) do
    windows = snapshot!(runtime).windows

    case Keyword.get(opts, :window) do
      nil -> List.first(windows) || raise ArgumentError, "the application has no windows"
      id -> Enum.find(windows, &(&1.id == id)) || raise ArgumentError, "no window #{id}"
    end
  end

  defp window_id(runtime, opts),
    do: Keyword.get_lazy(opts, :window, fn -> window(runtime, []).id end)

  defp resolve!(_elements, {x, y}) when is_number(x) and is_number(y), do: {x / 1, y / 1}

  defp resolve!(elements, target) when is_binary(target) do
    element =
      Enum.find(elements, &(&1.id == target)) || Enum.find(elements, &(&1.label == target))

    case element do
      nil ->
        raise ArgumentError,
              "no laid-out element with id or label #{inspect(target)} " <>
                "(only elements with an id are laid out; see find/3)"

      element ->
        {element.x + element.width / 2, element.y + element.height / 2}
    end
  end

  defp input!(runtime, window_id, kind, {x, y}, opts \\ []) do
    input =
      Map.merge(
        %{kind: Atom.to_string(kind), x: x, y: y},
        Map.new(opts, fn
          {:modifiers, mods} -> {:modifiers, Enum.map(mods, &to_string/1)}
          other -> other
        end)
      )

    case Runtime.inject_input(runtime, window_id, input) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "input #{kind} failed: #{inspect(reason)}"
    end
  end

  # Runs the input, waits for the application to handle what it caused and the window
  # to draw it, and returns the handled events.
  defp observe(runtime, window_id, fun) do
    :ok = Runtime.subscribe(runtime)
    source = GenServer.whereis(runtime)

    try do
      fun.()
      settle(runtime, window_id, @settle_ms)
      collect(source)
    after
      Runtime.unsubscribe(runtime)
      flush(source)
    end
  end

  defp settle(runtime, window_id, ms) do
    Process.sleep(ms)
    _ = Runtime.await_frame(runtime, window_id)
    :ok
  end

  defp collect(runtime) do
    receive do
      {:gpui, ^runtime, %GPUI.Runtime.Update{events: events}} -> events ++ collect(runtime)
    after
      0 -> []
    end
  end

  defp flush(runtime) do
    receive do
      {:gpui, ^runtime, %GPUI.Runtime.Update{}} -> flush(runtime)
    after
      0 -> :ok
    end
  end
end
