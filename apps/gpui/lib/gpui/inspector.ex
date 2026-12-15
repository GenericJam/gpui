defmodule GPUI.Inspector do
  @moduledoc """
  Inspects and drives a running GPUI application the way a person would: where every
  element is on screen, what is under a point, real pointer, key and text input dispatched
  into the window (hit testing, drag thresholds, drop targets and focused inputs included,
  whichever window has focus), screenshots, and what each action changed.

  Every function takes a `GPUI.Runtime` (`runtimes/0` lists this node's) and options:

    * `:window` - a window id; the first window by default.

  Positions are window points from the content's top-left. A *target* is an element `id`,
  an accessibility label, a text run's text, or `{x, y}`.

  Actions (`click/3`, `drag/4`, `type/3`, `key/3`, ...) return the events the application
  handled and an `effect`: how many events, which root assigns changed, and whether the
  window drew a new frame, so "did that do anything?" has an answer.

  Layout and input come from the display (`GPUI.Display.inspect_layout/2`,
  `inject_input/3`, `inspect_window/3`; the native display records layout once anything
  asks). A renderer-independent test display has a tree and assigns but no layout. With
  `GPUI_INSPECT=1` each runtime opens a local endpoint for `mix gpui.inspect`
  (`GPUI.Inspector.Server`) and keeps a log of recent `Logger` messages (`logs/1`).

      runtime = hd(GPUI.Inspector.runtimes())
      GPUI.Inspector.find(runtime, "Take apart")
      GPUI.Inspector.drag(runtime, "grip-doc-1-page-a", "row-doc-1-2")
      #=> %{outcome: "dropped on row-doc-1-2 (after)", effect: %{...}, events: [...]}
  """

  alias GPUI.Runtime

  @settle_ms 60
  @layout_attempts 20

  @typedoc "An element id, an accessibility label, a text run's text, or a window point."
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

  @doc """
  The runtime's windows: `id`, `title`, `size` and, from the display, `platform`, its
  `screen` bounds (points), `scale` and whether it is `focused`.
  """
  @spec windows(GenServer.server()) :: [map()]
  def windows(runtime) do
    for window <- snapshot!(runtime).windows do
      base = %{id: window.id, title: window[:title], size: size(window[:size])}

      case Runtime.inspect_window(runtime, window.id, "") do
        {:ok, %{window: info}} ->
          Map.merge(base, %{
            platform: info.platform,
            screen: Map.take(info, [:x, :y, :width, :height]),
            scale: info.scale,
            focused: info.focused
          })

        _unsupported ->
          base
      end
    end
  end

  defp size({w, h}), do: [w, h]
  defp size(other), do: other

  @doc """
  The window's elements as laid out in the last complete frame (containers, text runs and
  images): `id` (when it has one), `index` (pre-order position in the tree), `tag`, `x`,
  `y`, `width`, `height`, paint `order` (later is drawn over earlier), `features` (`click`,
  `drag_source`, `drop_target`, `pointer`, `focus`, `scroll`), `role`, `label`, `text`.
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
  Without `all: true`, nodes carrying none of those are left out and their children take
  their place.
  """
  @spec tree(GenServer.server(), keyword()) :: map() | [map()]
  def tree(runtime, opts \\ []) do
    window = window(runtime, opts)
    elements = layout_elements(runtime, window.id)
    by_id = for %{id: id} = e <- elements, id != nil, into: %{}, do: {id, e}
    by_index = Map.new(elements, &{&1.index, &1})
    {nodes, _next} = node(window.root.tree, 0, {by_id, by_index}, Keyword.get(opts, :all, false))

    case nodes do
      [root] -> root
      many -> many
    end
  end

  defp layout_elements(runtime, window_id) do
    layout(runtime, window: window_id).elements
  rescue
    ArgumentError -> []
  end

  # Walks the payload in the order the native renderer numbers it: every element and
  # every bare text child counts one; a <text> element's own string is part of it.
  # Text runs and images are laid out without their id, so they match by position.
  defp node(%{type: :text, attrs: attrs, children: children}, index, laid_out, _all?) do
    text = children |> Enum.filter(&is_binary/1) |> Enum.join()
    bounds = match(laid_out, nil, index, fn e -> e.text == text end)
    {[compact(%{tag: :text, id: attrs[:id], text: text}, bounds)], index + 1}
  end

  defp node(%{type: type, attrs: attrs, children: children}, index, laid_out, all?) do
    {children, next} =
      Enum.flat_map_reduce(children, index + 1, fn child, at ->
        node(child, at, laid_out, all?)
      end)

    {texts, elements} = Enum.split_with(children, &is_binary/1)
    id = attrs[:id]
    tag = Atom.to_string(type)
    bounds = match(laid_out, if(type != :img, do: id), index, &(&1.tag == tag))

    events =
      for {key, value} <- attrs,
          name = Atom.to_string(key),
          String.starts_with?(name, "phx-"),
          into: %{},
          do: {String.replace_prefix(name, "phx-", ""), value}

    node =
      compact(
        %{
          tag: type,
          id: id,
          text: if(texts == [], do: nil, else: Enum.join(texts, " ")),
          label: attrs[:accessibility_label] || attrs[:label] || attrs[:title],
          events: if(events == %{}, do: nil, else: events),
          drag_id: attrs[:drag_id],
          class: if(all?, do: attrs[:class]),
          children: elements
        },
        bounds
      )

    keep? = all? or Enum.any?([:id, :text, :label, :events, :drag_id], &Map.has_key?(node, &1))
    {if(keep?, do: [node], else: elements), next}
  end

  defp node(text, index, _laid_out, _all?) when is_binary(text), do: {[text], index + 1}

  defp node(value, index, _laid_out, _all?) when is_number(value) or is_atom(value),
    do: {[to_string(value)], index + 1}

  defp node(_other, index, _laid_out, _all?), do: {[], index}

  # The laid-out element for a node: by id, else by tree position when it looks the same.
  defp match({by_id, by_index}, id, index, same?) do
    cond do
      id && by_id[id] -> by_id[id]
      (element = by_index[index]) && element.id == id && same?.(element) -> element
      true -> nil
    end
  end

  defp compact(node, laid_out) do
    node
    |> Map.merge(%{
      bounds: laid_out && Map.take(laid_out, [:x, :y, :width, :height]),
      features: laid_out && laid_out.features
    })
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  @doc """
  Laid-out elements whose id, accessibility label or text is `query` or contains it
  (case-insensitive), in paint order.
  """
  @spec find(GenServer.server(), String.t(), keyword()) :: [map()]
  def find(runtime, query, opts \\ []) when is_binary(query) do
    matching(layout(runtime, opts).elements, query)
  end

  defp matching(elements, query) do
    needle = String.downcase(query)

    Enum.filter(elements, fn element ->
      [element.id, element.label, element.text]
      |> Enum.reject(&is_nil/1)
      |> Enum.any?(&String.contains?(String.downcase(&1), needle))
    end)
  end

  @doc """
  What is under a point: `stack` (every laid-out element containing it, topmost first),
  `top`, and per interaction the topmost element that handles it (`click`,
  `drag_source`, `drop_target`, ...): the one a press, drag or drop there reaches.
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
          do: {feature, name(element)}

    %{
      point: [x, y],
      top: (top = List.first(stack)) && name(top),
      handlers: handlers,
      stack: Enum.map(stack, &summary/1)
    }
  end

  defp name(%{id: id}) when is_binary(id), do: id
  defp name(%{text: text}) when is_binary(text), do: "text #{inspect(text)}"
  defp name(%{tag: tag, index: index}), do: "#{tag} ##{index}"

  defp summary(element),
    do:
      element
      |> Map.take([:id, :tag, :features, :label, :text])
      |> Map.reject(&(elem(&1, 1) in [nil, []]))

  ## Input

  @doc """
  Moves the pointer to `target` and clicks there (press and release). Options:
  `:modifiers` (`"shift"`, `"alt"`, `"ctrl"`, `"cmd"`, `"primary"`), `:button`
  (`"left"`, `"right"`, `"middle"`).
  """
  @spec click(GenServer.server(), target(), keyword()) :: map()
  def click(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    elements = layout(runtime, window: window_id).elements
    point = resolve!(elements, target)

    press = [
      button: Keyword.get(opts, :button, "left"),
      modifiers: Keyword.get(opts, :modifiers, [])
    ]

    act(runtime, window_id, %{point: Tuple.to_list(point), hit: hit(elements, point)}, fn ->
      input!(runtime, window_id, :move, point)
      input!(runtime, window_id, :down, point, press)
      input!(runtime, window_id, :up, point, press)
    end)
  end

  @doc """
  Presses at `from`, moves to `to` in `:steps` moves (default 12, a frame apart) and
  releases. Returns an `outcome`: where it dropped, or why not (no drag source under the
  press, never over a drop target, or released over something that is no drop target).
  """
  @spec drag(GenServer.server(), target(), target(), keyword()) :: map()
  def drag(runtime, from, to, opts \\ []) do
    window_id = window_id(runtime, opts)
    elements = layout(runtime, window: window_id).elements
    {x0, y0} = start = resolve!(elements, from)
    {x1, y1} = finish = resolve!(elements, to)
    steps = max(Keyword.get(opts, :steps, 12), 1)
    start_hit = hit(elements, start)

    result =
      act(runtime, window_id, %{from: Tuple.to_list(start), to: Tuple.to_list(finish)}, fn ->
        input!(runtime, window_id, :move, start)
        input!(runtime, window_id, :down, start, button: "left")

        for step <- 1..steps do
          point = {x0 + (x1 - x0) * step / steps, y0 + (y1 - y0) * step / steps}
          input!(runtime, window_id, :move, point, button: "left")
          settle_frame(runtime, window_id, 16)
        end

        input!(runtime, window_id, :up, finish, button: "left")
      end)

    end_hit = hit(layout(runtime, window: window_id).elements, finish)

    Map.merge(result, %{
      outcome: drag_outcome(result.events, start_hit, end_hit),
      start_hit: start_hit,
      end_hit: end_hit
    })
  end

  defp drag_outcome(events, start_hit, end_hit) do
    by_type = Enum.group_by(events, & &1[:type])
    started = List.first(by_type[:item_drag_start] || [])
    dropped = List.first(by_type[:item_drop] || [])
    over = List.last(by_type[:item_drag_over] || [])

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

      watcher = start_hit.handlers["pointer"] ->
        pointer_events = length(by_type[:pointer] || [])
        "a pointer drag on #{watcher}: #{pointer_events} pointer events (it is no drag source)"

      true ->
        "no drag started: nothing under the press is a drag source (top: #{start_hit.top || "none"})"
    end
  end

  defp describe_release(%{handlers: %{"drop_target" => target}}), do: "drop target #{target}"
  defp describe_release(%{top: nil}), do: "no laid-out element"
  defp describe_release(%{top: top}), do: "#{top}, which is no drop target"

  @doc """
  Moves the pointer to `target` (hover). With `button: "left"` the button counts as held,
  continuing a press made with `down/3`.
  """
  @spec move(GenServer.server(), target(), keyword()) :: map()
  def move(runtime, target, opts \\ []) do
    pointer(runtime, :move, target, Keyword.take(opts, [:window, :button, :modifiers]))
  end

  @doc "Moves to `target` and presses the button there (and holds it; see `up/3`)."
  @spec down(GenServer.server(), target(), keyword()) :: map()
  def down(runtime, target, opts \\ []) do
    pointer(runtime, :down, target, Keyword.put_new(opts, :button, "left"))
  end

  @doc "Moves to `target` with the button held and releases it there."
  @spec up(GenServer.server(), target(), keyword()) :: map()
  def up(runtime, target, opts \\ []) do
    pointer(runtime, :up, target, Keyword.put_new(opts, :button, "left"))
  end

  defp pointer(runtime, kind, target, opts) do
    window_id = window_id(runtime, opts)
    elements = layout(runtime, window: window_id).elements
    point = resolve!(elements, target)
    press = Keyword.take(opts, [:button, :modifiers])

    act(runtime, window_id, %{point: Tuple.to_list(point), hit: hit(elements, point)}, fn ->
      if kind != :move,
        do: input!(runtime, window_id, :move, point, Keyword.take(press, [:button]))

      input!(runtime, window_id, kind, point, press)
    end)
  end

  @doc "Scrolls by `{dx, dy}` points with the pointer over `target` (positive `dy` scrolls down)."
  @spec scroll(GenServer.server(), target(), {number(), number()}, keyword()) :: map()
  def scroll(runtime, target, {dx, dy}, opts \\ []) do
    window_id = window_id(runtime, opts)
    point = resolve!(layout(runtime, window: window_id).elements, target)

    act(runtime, window_id, %{point: Tuple.to_list(point)}, fn ->
      input!(runtime, window_id, :move, point)
      input!(runtime, window_id, :scroll, point, delta_x: -dx, delta_y: -dy)
    end)
  end

  @doc """
  Scrolls the scrollable area holding `target` until `target` is fully inside it.
  `target` must be laid out (an id, label or text); returns its final bounds.
  """
  @spec scroll_to(GenServer.server(), String.t(), keyword()) :: map()
  def scroll_to(runtime, target, opts \\ []) when is_binary(target) do
    window_id = window_id(runtime, opts)
    scroll_into_view(runtime, window_id, target, 20)
  end

  defp scroll_into_view(runtime, window_id, target, attempts) do
    elements = layout(runtime, window: window_id).elements
    element = element!(elements, target)

    area =
      elements
      |> Enum.filter(&("scroll" in &1.features and contains_x?(&1, element)))
      |> Enum.min_by(&(&1.width * &1.height), fn -> nil end)

    cond do
      area == nil ->
        %{
          target: name(element),
          bounds: bounds(element),
          scrolled: false,
          note: "not in a scrollable area"
        }

      element.y >= area.y and element.y + element.height <= area.y + area.height ->
        %{target: name(element), bounds: bounds(element), area: name(area), scrolled: true}

      attempts == 0 ->
        raise ArgumentError, "couldn't scroll #{name(element)} into #{name(area)}"

      true ->
        dy =
          if element.y < area.y,
            do: element.y - area.y - 8,
            else: element.y + element.height - (area.y + area.height) + 8

        center = {area.x + area.width / 2, area.y + area.height / 2}
        input!(runtime, window_id, :move, center)
        input!(runtime, window_id, :scroll, center, delta_y: -dy)
        settle_frame(runtime, window_id, @settle_ms)
        scroll_into_view(runtime, window_id, target, attempts - 1)
    end
  end

  defp contains_x?(area, element),
    do: element.x >= area.x and element.x + element.width <= area.x + area.width + 1

  defp bounds(element), do: Map.take(element, [:x, :y, :width, :height])

  @doc ~S|Presses a keystroke (`"enter"`, `"down"`, `"shift-tab"`, `"ctrl-s"`, `"cmd-s"`) in the window.|
  @spec key(GenServer.server(), String.t(), keyword()) :: map()
  def key(runtime, keystroke, opts \\ []) when is_binary(keystroke) do
    window_id = window_id(runtime, opts)

    act(runtime, window_id, %{key: keystroke}, fn ->
      input!(runtime, window_id, :key, {0, 0}, key: keystroke)
    end)
  end

  @doc """
  Types `text` into the focused input, a keystroke per character as a keyboard would.
  With `into: target` it clicks `target` first to focus it.
  """
  @spec type(GenServer.server(), String.t(), keyword()) :: map()
  def type(runtime, text, opts \\ []) when is_binary(text) do
    window_id = window_id(runtime, opts)

    if target = opts[:into] do
      click(runtime, target, window: window_id)
    end

    # One character at a time, letting the application handle each before the next, as
    # a person types: a controlled input re-renders its value between keystrokes.
    act(runtime, window_id, %{typed: text}, fn ->
      for character <- String.graphemes(text) do
        input!(runtime, window_id, :text, {0, 0}, key: character)
        settle_frame(runtime, window_id, 30)
      end
    end)
  end

  ## Waiting and observing

  @doc """
  Waits until the application is quiet: no events left to handle and a frame drawn of
  the current state. Returns the runtime's revision.
  """
  @spec settle(GenServer.server(), keyword()) :: map()
  def settle(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    settle_quiet(runtime, window_id, Runtime.info(runtime).revision, 50)
  end

  defp settle_quiet(runtime, window_id, revision, attempts) do
    settle_frame(runtime, window_id, @settle_ms)
    now = Runtime.info(runtime).revision

    if now == revision or attempts == 0,
      do: %{revision: now, quiet: now == revision},
      else: settle_quiet(runtime, window_id, now, attempts - 1)
  end

  @doc """
  Waits until an element matching `query` (as `find/3`) is laid out, or with
  `gone: true` until none is; `:timeout` in ms (default 5000). Returns the matches.
  """
  @spec wait_for(GenServer.server(), String.t(), keyword()) :: map()
  def wait_for(runtime, query, opts \\ []) when is_binary(query) do
    window_id = window_id(runtime, opts)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 5_000)
    wait_loop(runtime, window_id, query, Keyword.get(opts, :gone, false), deadline)
  end

  defp wait_loop(runtime, window_id, query, gone?, deadline) do
    found = matching(layout(runtime, window: window_id).elements, query)

    cond do
      gone? and found == [] ->
        %{query: query, gone: true}

      not gone? and found != [] ->
        %{query: query, found: found}

      System.monotonic_time(:millisecond) >= deadline ->
        raise ArgumentError,
              "timed out waiting for #{inspect(query)} to #{if gone?, do: "disappear", else: "appear"}"

      true ->
        Process.sleep(100)
        _ = Runtime.await_frame(runtime, window_id)
        wait_loop(runtime, window_id, query, gone?, deadline)
    end
  end

  @doc "The last `limit` events the application handled (newest last)."
  @spec events(GenServer.server(), pos_integer()) :: [map()]
  def events(runtime, limit \\ 50), do: runtime |> Runtime.events() |> Enum.take(-limit)

  @doc "The window's root view assigns."
  @spec assigns(GenServer.server(), keyword()) :: map()
  def assigns(runtime, opts \\ []), do: window(runtime, opts).root.assigns

  @doc """
  Open dialogs in the window: `id`, `title` and the `buttons` in them (id, label or text),
  each pressable with `click/3`.
  """
  @spec dialogs(GenServer.server(), keyword()) :: [map()]
  def dialogs(runtime, opts \\ []) do
    window = window(runtime, opts)

    for %{type: :ui_dialog, attrs: attrs} = dialog <- descendants(window.root.tree),
        attrs[:open] != false do
      buttons =
        for %{attrs: button_attrs} = node <- descendants(dialog),
            Map.has_key?(button_attrs, :"phx-click"),
            do:
              %{id: button_attrs[:id], label: button_attrs[:label], text: text_of(node)}
              |> Map.reject(&(elem(&1, 1) in [nil, ""]))

      %{id: attrs[:id], title: attrs[:title], buttons: buttons}
    end
  end

  defp descendants(%{children: children} = node),
    do: [node | Enum.flat_map(children, &descendants/1)]

  defp descendants(_leaf), do: []

  defp text_of(%{children: children}),
    do: children |> Enum.map(&text_of/1) |> Enum.reject(&(&1 == "")) |> Enum.join(" ")

  defp text_of(text) when is_binary(text), do: text
  defp text_of(_other), do: ""

  @doc """
  Writes a PNG of the window to `path`. X11 windows are read directly; elsewhere the
  platform's capture tool takes the window's screen rectangle (`screencapture` on macOS,
  PowerShell on Windows, `grim` on Wayland), so overlapping windows show on those.
  """
  @spec screenshot(GenServer.server(), Path.t(), keyword()) :: map()
  def screenshot(runtime, path, opts \\ []) do
    window_id = window_id(runtime, opts)
    path = Path.expand(path)
    File.mkdir_p!(Path.dirname(path))

    case Runtime.inspect_window(runtime, window_id, path) do
      {:ok, %{captured: captured}} when is_binary(captured) ->
        %{path: captured, method: "x11"}

      {:ok, %{window: window, capture_error: error}} ->
        capture_rect(window, path, error)

      {:error, :unsupported} ->
        raise ArgumentError, "this display can't take screenshots"

      {:error, reason} ->
        raise ArgumentError, "screenshot failed: #{inspect(reason)}"
    end
  end

  defp capture_rect(%{platform: "macos"} = w, path, _error) do
    rect = Enum.map_join([w.x, w.y, w.width, w.height], ",", &round/1)
    run_capture("screencapture", ["-x", "-R", rect, path], path)
  end

  defp capture_rect(%{platform: "windows"} = w, path, _error) do
    s = w.scale
    [x, y, width, height] = Enum.map([w.x * s, w.y * s, w.width * s, w.height * s], &round/1)

    script = """
    Add-Type -AssemblyName System.Drawing
    $b = New-Object System.Drawing.Bitmap #{width}, #{height}
    $g = [System.Drawing.Graphics]::FromImage($b)
    $g.CopyFromScreen(#{x}, #{y}, 0, 0, $b.Size)
    $b.Save('#{String.replace(path, "'", "''")}', [System.Drawing.Imaging.ImageFormat]::Png)
    """

    run_capture("powershell", ["-NoProfile", "-Command", script], path)
  end

  defp capture_rect(%{platform: "wayland"} = w, path, _error) do
    geometry = "#{round(w.x)},#{round(w.y)} #{round(w.width)}x#{round(w.height)}"
    run_capture("grim", ["-g", geometry, path], path)
  end

  defp capture_rect(window, _path, error) do
    raise ArgumentError,
          "no way to capture a #{window.platform} window#{if error, do: " (#{error})"}"
  end

  defp run_capture(tool, args, path) do
    case System.find_executable(tool) do
      nil ->
        raise ArgumentError, "screenshots here need `#{tool}`, which isn't installed"

      exe ->
        case System.cmd(exe, args, stderr_to_stdout: true) do
          {_out, 0} -> %{path: path, method: tool}
          {out, status} -> raise ArgumentError, "#{tool} failed (#{status}): #{String.trim(out)}"
        end
    end
  end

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
    element = element!(elements, target)
    {element.x + element.width / 2, element.y + element.height / 2}
  end

  # By id, then label, then a text run's exact text; the topmost when several match.
  defp element!(elements, target) do
    topmost = fn list -> Enum.max_by(list, & &1.order, fn -> nil end) end

    topmost.(Enum.filter(elements, &(&1.id == target))) ||
      topmost.(Enum.filter(elements, &(&1.label == target))) ||
      topmost.(Enum.filter(elements, &(&1.text == target))) ||
      raise ArgumentError,
            "no laid-out element with id, label or text #{inspect(target)}" <>
              suggestion(elements, target)
  end

  defp suggestion(elements, target) do
    case matching(elements, target) |> Enum.take(5) |> Enum.map(&name/1) do
      [] -> ""
      close -> "; close: #{Enum.join(close, ", ")}"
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

  # Runs the input, waits for the application to handle what it caused and the window to
  # draw it, and returns `result` with the handled events and the effect.
  defp act(runtime, window_id, result, fun) do
    :ok = Runtime.subscribe(runtime)
    source = GenServer.whereis(runtime)
    before = effect_probe(runtime, window_id)

    try do
      fun.()
      settle_frame(runtime, window_id, @settle_ms)
      events = collect(source)

      Map.merge(result, %{
        events: events,
        effect: effect(before, effect_probe(runtime, window_id), events)
      })
    after
      Runtime.unsubscribe(runtime)
      flush(source)
    end
  end

  defp effect_probe(runtime, window_id) do
    assigns = window(runtime, window: window_id).root.assigns

    frame =
      case Runtime.frame_token(runtime, window_id) do
        {:ok, generation} -> generation
        _unavailable -> nil
      end

    {assigns, frame}
  end

  defp effect({assigns_before, frame_before}, {assigns_after, frame_after}, events) do
    changed =
      for key <- Enum.uniq(Map.keys(assigns_before) ++ Map.keys(assigns_after)),
          Map.get(assigns_before, key) != Map.get(assigns_after, key),
          do: key

    redrawn = frame_before != nil and frame_after != frame_before

    %{
      handled: length(events),
      assigns_changed: Enum.sort(changed),
      redrawn: redrawn,
      verdict:
        cond do
          changed != [] -> "changed state"
          events != [] -> "handled, no state change"
          # A control's own state (a menu opening, hover) redraws without telling the app.
          redrawn -> "no app event; the window redrew (a control's own change or hover)"
          true -> "no effect: nothing handled"
        end
    }
  end

  defp settle_frame(runtime, window_id, ms) do
    Process.sleep(ms)
    _ = Runtime.await_frame(runtime, window_id)
    :ok
  end

  defp collect(runtime, batches \\ []) do
    receive do
      {:gpui, ^runtime, %GPUI.Runtime.Update{events: events}} ->
        collect(runtime, [events | batches])
    after
      0 -> batches |> Enum.reverse() |> Enum.concat()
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
