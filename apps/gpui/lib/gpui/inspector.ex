defmodule GPUI.Inspector do
  @moduledoc """
  Inspects and drives a running GPUI application the way a person would, with the
  waiting a test runner does: where every element is and what state it is in, what is
  under a point, real pointer, key and text input dispatched into the window (hit
  testing, drag thresholds, drop targets and focused inputs included, whichever window
  has focus), the application's menus and file dialogs, screenshots, assertions that
  retry until they hold, and what each action changed.

  Every function takes a `GPUI.Runtime` (`runtimes/0` lists this node's) and options:

    * `:window` - a window id; the first window by default.

  Positions are window points from the content's top-left. A *target* is an element id,
  an accessibility label, a text run's text, `{x, y}`, or a selector such as
  `[role: "button", name: "Save"]` or `%{text: "/^Total/", within: "summary"}` (see
  `GPUI.Inspector.Locator`).

  ## Elements and their state

  `layout/2`, `find/3` and `tree/2` give each element its bounds, `features` (the
  interactions it handles) and state: `visible` (non-zero size, inside the window and not
  clipped away by a scrolling or clipping container), `enabled`, `checked`, `selected`,
  `value` (inputs and selects), `focused`, `editable`, its `role` and accessible `name`.
  `aria_snapshot/2` gives the same as a compact accessibility tree.

  ## Actions wait until they can act

  Before acting on an element target, an action waits (up to `:timeout` ms, 5000 by
  default) until it can: the target exists and, depending on the action, is visible
  (scrolled into view first when inside a scrollable area), stable (the same bounds two
  frames running), enabled, editable, and would itself receive input at the point aimed
  at (nothing else that handles input drawn over it, no open dialog in front of it). On
  timeout the error names the check that failed and what covers the element. `force:
  true` skips the checks.

  Actions (`click/3`, `fill/4`, `check/3`, `drag/4`, `press/3`, `menu/3`, ...) return the
  events the application handled and an `effect`: how many events, which root assigns
  changed, and whether the window drew a new frame, so "did that do anything?" has an
  answer. `expect/4` asserts a condition, retrying until it holds.

  Layout, input and pixels come from the display (`c:GPUI.Display.inspect_layout/2`,
  `inject_input/3`, `inspect_window/2`, `capture_window/3`, `native_ui/2`; the native
  display records layout once anything asks). A renderer-independent test display has a
  tree and assigns but no layout. With `GPUI_INSPECT=1` each runtime opens a local
  endpoint for `mix gpui.inspect` and agents (`GPUI.Inspector.Server`), keeps a log of
  recent `Logger` messages (`logs/1`), holds file dialogs for `file_chooser/3` and
  records what the app opens with the system for `opened/2`.

      runtime = hd(GPUI.Inspector.runtimes())
      GPUI.Inspector.fill(runtime, [role: "textbox", name: "Title"], "Invoice")
      GPUI.Inspector.click(runtime, [role: "button", name: "Save"])
      GPUI.Inspector.expect(runtime, "status", text: "Saved")
  """

  alias GPUI.Inspector.{Locator, Model, Screenshot}
  alias GPUI.Runtime

  @settle_ms 60
  @layout_attempts 20
  @timeout 5_000
  @scroll_attempts 20

  @pointer_checks [:visible, :stable, :enabled, :receives]
  @hover_checks [:visible, :stable, :receives]
  @state_keys [:role, :name, :visible, :enabled, :checked, :selected, :value, :focused, :editable]

  @typedoc "An element id, label or text, a window point, or a selector (`GPUI.Inspector.Locator`)."
  @type target :: Locator.t()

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

      case Runtime.inspect_window(runtime, window.id) do
        {:ok, info} ->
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
  The window's elements as laid out in the last complete frame (containers, text runs,
  images, inputs and controls): `id` (when it has one), `index` (pre-order position in
  the tree), `tag`, `x`, `y`, `width`, `height`, paint `order` (later is drawn over
  earlier), `features` (`click`, `drag_source`, `drop_target`, `pointer`, `focus`,
  `scroll`), `role`, `name`, `label`, `text`, and state: `visible`, `enabled`, `checked`,
  `selected`, `value`, `focused`, `editable` (each when it applies).
  """
  @spec layout(GenServer.server(), keyword()) :: map()
  def layout(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    model = model(runtime, window_id)

    %{
      window_id: window_id,
      frame: model.frame,
      width: elem(model.viewport, 2),
      height: elem(model.viewport, 3),
      elements: Enum.map(model.elements, &Model.public/1)
    }
  end

  defp model(runtime, window_id) do
    layout = fresh_layout(runtime, window_id, @layout_attempts)
    Model.build(layout, window(runtime, window: window_id).root.tree)
  end

  defp fresh_layout(runtime, window_id, attempts) do
    case Runtime.inspect_layout(runtime, window_id) do
      {:ok, %{frame: frame, newly_enabled: false} = layout} when frame > 0 ->
        layout

      {:ok, _not_yet} when attempts > 0 ->
        # Recording was just turned on, or no frame has been drawn since: draw one.
        _ = Runtime.request_frame(runtime)
        _ = Runtime.await_frame(runtime, window_id)
        Process.sleep(16)
        fresh_layout(runtime, window_id, attempts - 1)

      {:ok, layout} ->
        layout

      {:error, :unsupported} ->
        raise ArgumentError, "this display has no layout to inspect (not GPUI.Display.Native)"

      {:error, reason} ->
        raise ArgumentError, "layout unavailable: #{inspect(reason)}"
    end
  end

  @doc """
  The window's rendered tree, each node with its `tag`, `id`, `text`, `label`, `events`
  (`phx-*` names and values), `drag_id` and, when laid out, `bounds`, `features` and its
  state (`role`, `name`, `visible`, `enabled`, `checked`, `selected`, `value`,
  `focused`, `editable`). Without `all: true`, nodes carrying none of those are left out
  and their children take their place.
  """
  @spec tree(GenServer.server(), keyword()) :: map() | [map()]
  def tree(runtime, opts \\ []) do
    window = window(runtime, opts)

    laid_out =
      try do
        model(runtime, window.id).elements
      rescue
        ArgumentError -> []
      end

    by_index = Map.new(laid_out, &{&1.index, &1})
    by_id = for %{id: id} = e <- laid_out, id != nil, into: %{}, do: {id, e}
    {nodes, _next} = node(window.root.tree, 0, {by_id, by_index}, Keyword.get(opts, :all, false))

    case nodes do
      [root] -> root
      many -> many
    end
  end

  # Walks the payload in the order the native renderer numbers it: every element and
  # every bare text child counts one; a <text> element's own string is part of it.
  defp node(%{type: :text, attrs: attrs, children: children}, index, laid_out, _all?) do
    text = children |> Enum.filter(&is_binary/1) |> Enum.join()
    element = match(laid_out, attrs[:id], index, fn e -> e[:text] == text end)
    {[compact(%{tag: :text, id: attrs[:id], text: text}, element)], index + 1}
  end

  defp node(%{type: type, attrs: attrs, children: children}, index, laid_out, all?) do
    {children, next} =
      Enum.flat_map_reduce(children, index + 1, fn child, at ->
        node(child, at, laid_out, all?)
      end)

    {texts, elements} = Enum.split_with(children, &is_binary/1)
    id = attrs[:id]
    tag = Atom.to_string(type)
    element = match(laid_out, id, index, &(&1.tag == tag))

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
        element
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

  defp compact(node, nil), do: Map.reject(node, fn {_key, value} -> value in [nil, []] end)

  defp compact(node, element) do
    node
    |> Map.merge(%{bounds: bounds(element), features: element.features})
    |> Map.merge(Map.take(element, @state_keys))
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  @doc """
  Laid-out elements matching `query`, in paint order. A string matches elements whose id,
  label, name or text contains it (case-insensitive); a selector (see
  `GPUI.Inspector.Locator`) matches as it does for actions, every match.
  """
  @spec find(GenServer.server(), String.t() | target(), keyword()) :: [map()]
  def find(runtime, query, opts \\ []) do
    window_id = window_id(runtime, opts)

    model(runtime, window_id)
    |> matching(query)
    |> Enum.map(&Model.public/1)
  end

  defp matching(model, query) when is_binary(query) do
    needle = String.downcase(query)

    Enum.filter(model.elements, fn element ->
      [element.id, element.label, element.name, element[:text]]
      |> Enum.filter(&is_binary/1)
      |> Enum.any?(&String.contains?(String.downcase(&1), needle))
    end)
  end

  defp matching(model, selector), do: Locator.all(model, selector)

  @doc """
  What is under a point: `stack` (every laid-out element containing it, topmost first),
  `top`, and per interaction the topmost element that handles it (`click`,
  `drag_source`, `drop_target`, ...): the one a press, drag or drop there reaches.
  """
  @spec at(GenServer.server(), {number(), number()}, keyword()) :: map()
  def at(runtime, {x, y}, opts \\ []) do
    hit(model(runtime, window_id(runtime, opts)), {x, y})
  end

  defp hit(model, point) do
    stack = Model.stack(model, point)

    handlers =
      for feature <- ~w(click drag_source drop_target pointer focus scroll),
          element = Enum.find(stack, &(feature in &1.features)),
          into: %{},
          do: {feature, name(element)}

    %{
      point: Tuple.to_list(point),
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

  @doc """
  The window as an accessibility tree, the way an agent reads a page: each visible
  element with a role, its accessible name and state, and the text between them, nested
  as on screen. Returns `%{snapshot: text}` in a YAML-like outline, an element's `#id`
  after its name when it has one (a target an action can use as it is):

      - button "Save" #save [disabled]
      - textbox "Title" #title: Invoice
      - checkbox "Send copy" #copy [checked]
      - list:
        - listitem "First" #row-1
        - text: More below

  `format: :tree` returns the nodes instead (`role`, `name`, `id`, state, `children`).
  `within: target` limits it to one element.
  """
  @spec aria_snapshot(GenServer.server(), keyword()) :: map()
  def aria_snapshot(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    model = model(runtime, window_id)

    roots =
      case opts[:within] do
        nil ->
          [0]

        within ->
          case Locator.one(model, within) do
            {:ok, element} -> [element.index]
            {:point, _point} -> raise ArgumentError, "within: needs an element, not a point"
            {:error, message} -> raise ArgumentError, message
          end
      end

    nodes = Enum.flat_map(roots, &Model.aria(model, &1))

    case opts[:format] do
      format when format in [:tree, "tree"] -> %{nodes: nodes}
      _yaml -> %{snapshot: IO.iodata_to_binary(Enum.map(nodes, &outline(&1, 0)))}
    end
  end

  defp outline(%{role: "text", name: name}, depth),
    do: [indent(depth), "- text: ", name, "\n"]

  defp outline(node, depth) do
    name = if node[:name], do: " #{inspect(node.name)}", else: ""
    id = if node[:id], do: " ##{node.id}", else: ""

    flags =
      for {key, value} <- [
            checked: node[:checked],
            selected: node[:selected],
            expanded: node[:expanded],
            focused: node[:focused],
            live: node[:live],
            disabled: node[:enabled] == false
          ],
          value not in [nil, false],
          do: if(value == true, do: "#{key}", else: "#{key}=#{value}")

    flags = if flags == [], do: "", else: " [#{Enum.join(flags, ", ")}]"
    value = if node[:value] in [nil, ""], do: "", else: ": #{node.value}"
    children = node[:children] || []
    head = [indent(depth), "- ", node.role, name, id, flags, value]

    if children == [],
      do: [head, "\n"],
      else: [head, ":\n" | Enum.map(children, &outline(&1, depth + 1))]
  end

  defp indent(depth), do: String.duplicate("  ", depth)

  ## Acting

  @doc """
  Clicks `target`: moves the pointer to its centre, presses and releases. Waits until it
  is visible, stable, enabled and receives the click. Options: `:modifiers` (`"shift"`,
  `"alt"`, `"ctrl"`, `"cmd"`, `"primary"`), `:button` (`"left"`, `"right"`, `"middle"`),
  `:click_count`, `:timeout`, `:force`.
  """
  @spec click(GenServer.server(), target(), keyword()) :: map()
  def click(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)
    press = press_opts(opts)
    clicks = max(Keyword.get(opts, :click_count, 1), 1)

    act(runtime, window_id, aimed(element, point, model), fn ->
      input!(runtime, window_id, :move, point)

      for count <- 1..clicks do
        input!(runtime, window_id, :down, point, [clicks: count] ++ press)
        input!(runtime, window_id, :up, point, [clicks: count] ++ press)
      end
    end)
  end

  @doc "Double-clicks `target` (a second press and release with click count 2); as `click/3`."
  @spec dblclick(GenServer.server(), target(), keyword()) :: map()
  def dblclick(runtime, target, opts \\ []),
    do: click(runtime, target, Keyword.put(opts, :click_count, 2))

  @doc "Moves the pointer over `target`, once it is visible, stable and would receive it."
  @spec hover(GenServer.server(), target(), keyword()) :: map()
  def hover(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @hover_checks, opts)

    act(runtime, window_id, aimed(element, point, model), fn ->
      input!(runtime, window_id, :move, point, Keyword.take(opts, [:modifiers]))
    end)
  end

  defp aimed(element, point, model) do
    %{
      target: element && Model.describe(element),
      point: Tuple.to_list(point),
      hit: hit(model, point)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp press_opts(opts) do
    [button: Keyword.get(opts, :button, "left"), modifiers: Keyword.get(opts, :modifiers, [])]
  end

  @doc """
  Presses at `from`, moves to `to` in `:steps` moves (default 12, a frame apart) and
  releases. Returns an `outcome`: where it dropped, or why not (no drag source under the
  press, never over a drop target, or released over something that is no drop target).
  """
  @spec drag(GenServer.server(), target(), target(), keyword()) :: map()
  def drag(runtime, from, to, opts \\ []) do
    window_id = window_id(runtime, opts)
    {_source, start, model} = locate!(runtime, window_id, from, @hover_checks, opts)
    {_target, finish, _model} = locate!(runtime, window_id, to, [:visible, :stable], opts)
    {x0, y0} = start
    {x1, y1} = finish
    steps = max(Keyword.get(opts, :steps, 12), 1)
    start_hit = hit(model, start)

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

    end_hit = hit(model(runtime, window_id), finish)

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
  Moves the pointer to `target` without the checks `hover/3` waits for. With `button:
  "left"` the button counts as held, continuing a press made with `down/3`.
  """
  @spec move(GenServer.server(), target(), keyword()) :: map()
  def move(runtime, target, opts \\ []) do
    pointer(runtime, :move, target, Keyword.take(opts, [:window, :button, :modifiers, :timeout]))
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
    {element, point, model} = locate!(runtime, window_id, target, [], opts)
    press = Keyword.take(opts, [:button, :modifiers])

    act(runtime, window_id, aimed(element, point, model), fn ->
      if kind != :move,
        do: input!(runtime, window_id, :move, point, Keyword.take(press, [:button]))

      input!(runtime, window_id, kind, point, press)
    end)
  end

  @doc "Scrolls by `{dx, dy}` points with the pointer over `target` (positive `dy` scrolls down)."
  @spec scroll(GenServer.server(), target(), {number(), number()}, keyword()) :: map()
  def scroll(runtime, target, {dx, dy}, opts \\ []) do
    window_id = window_id(runtime, opts)
    {_element, point, _model} = locate!(runtime, window_id, target, [], opts)

    act(runtime, window_id, %{point: Tuple.to_list(point)}, fn ->
      input!(runtime, window_id, :move, point)
      input!(runtime, window_id, :scroll, point, delta_x: -dx, delta_y: -dy)
    end)
  end

  @doc """
  Scrolls the scrollable areas holding `target` until it is in view; returns its bounds
  and whether it is `visible`.
  """
  @spec scroll_to(GenServer.server(), target(), keyword()) :: map()
  def scroll_to(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    {element, _point, _model} = locate!(runtime, window_id, target, [:visible], opts)
    %{target: Model.describe(element), bounds: bounds(element), visible: element.visible}
  end

  @doc ~S"""
  Presses a keystroke (`"enter"`, `"down"`, `"shift-tab"`, `"ctrl-s"`, `"cmd-s"`,
  `"primary-s"`) through the window's key bindings and focused input. Options:
  `target:` focuses that element first (as `focus/3`); `modifiers:` adds held modifiers
  (`["shift", "primary"]`).
  """
  @spec press(GenServer.server(), String.t(), keyword()) :: map()
  def press(runtime, keystroke, opts \\ []) when is_binary(keystroke) do
    window_id = window_id(runtime, opts)
    if target = opts[:target], do: focus(runtime, target, Keyword.put(opts, :window, window_id))
    keystroke = keystroke(Keyword.get(opts, :modifiers, []), keystroke)

    act(runtime, window_id, %{key: keystroke}, fn ->
      input!(runtime, window_id, :key, {0, 0}, key: keystroke)
    end)
  end

  defp keystroke(modifiers, key) do
    names =
      Enum.map(modifiers, fn
        modifier when modifier in ["primary", :primary] -> "secondary"
        modifier -> to_string(modifier)
      end)

    key = String.replace(key, ~r/(^|-)primary-/, "\\1secondary-")
    Enum.join(names ++ [key], "-")
  end

  @doc """
  Types `text` into the focused input, a keystroke per character as a keyboard would.
  With `into: target` it clicks `target` first to focus it.
  """
  @spec type(GenServer.server(), String.t(), keyword()) :: map()
  def type(runtime, text, opts \\ []) when is_binary(text) do
    window_id = window_id(runtime, opts)

    if target = opts[:into] do
      click(runtime, target, Keyword.put(opts, :window, window_id))
    end

    act(runtime, window_id, %{typed: text}, fn -> type_characters(runtime, window_id, text) end)
  end

  # One character at a time, letting the application handle each before the next, as a
  # person types: a controlled input re-renders its value between keystrokes.
  defp type_characters(runtime, window_id, text) do
    for character <- String.graphemes(text) do
      input!(runtime, window_id, :text, {0, 0}, key: character)
      settle_frame(runtime, window_id, 30)
    end
  end

  @doc """
  Replaces the text of the input `target` with `text`: focuses it, selects all, and
  types `text` (a controlled input sees every keystroke, as from a keyboard). Waits until
  it is visible, enabled and editable, and afterwards until it shows `text`; fails with
  the value it shows instead when the application rewrote it.
  """
  @spec fill(GenServer.server(), target(), String.t(), keyword()) :: map()
  def fill(runtime, target, text, opts \\ []) when is_binary(text) do
    window_id = window_id(runtime, opts)
    checks = [:visible, :enabled, :editable]
    {element, point, model} = locate!(runtime, window_id, target, checks, opts)

    result =
      act(runtime, window_id, Map.put(aimed(element, point, model), :filled, text), fn ->
        focus_for_typing(runtime, window_id, element, point)
        input!(runtime, window_id, :key, {0, 0}, key: "secondary-a")
        settle_frame(runtime, window_id, 30)

        if text == "",
          do: input!(runtime, window_id, :key, {0, 0}, key: "backspace"),
          else: type_characters(runtime, window_id, text)
      end)

    case element.value do
      nil ->
        result

      _reports_its_value ->
        value = await_value!(runtime, window_id, element, text, "fill", opts)
        Map.put(result, :value, value)
    end
  end

  @doc "Empties the input `target`; as `fill(runtime, target, \"\")`."
  @spec clear(GenServer.server(), target(), keyword()) :: map()
  def clear(runtime, target, opts \\ []), do: fill(runtime, target, "", opts)

  defp focus_for_typing(_runtime, _window_id, %{focused: true}, _point), do: :ok

  defp focus_for_typing(runtime, window_id, element, point) do
    input!(runtime, window_id, :focus, {0, 0}, key: element.id || "")
  rescue
    # Not focusable by id: focus it as a person would, by clicking it.
    ArgumentError ->
      input!(runtime, window_id, :move, point)
      input!(runtime, window_id, :down, point, button: "left")
      input!(runtime, window_id, :up, point, button: "left")
      settle_frame(runtime, window_id, 30)
  end

  defp await_value!(runtime, window_id, element, wanted, action, opts) do
    case poll(
           runtime,
           window_id,
           opts,
           fn model -> observe_same(model, element, :value) end,
           &(&1 == wanted)
         ) do
      {:ok, value} ->
        value

      {:timeout, observed} ->
        raise ArgumentError,
              "#{action} #{Model.describe(element)}: it shows #{inspect(observed)}, not " <>
                "#{inspect(wanted)} (the application rewrote or refused the input?)"
    end
  end

  # The same element in a later layout (by id, else tree position).
  defp same(model, element) do
    Enum.find(model.elements, fn e ->
      if element.id, do: e.id == element.id, else: e.index == element.index
    end)
  end

  defp observe_same(model, element, key) do
    case same(model, element) do
      nil -> {:missing, "#{Model.describe(element)} is gone"}
      found -> {:observed, Map.get(found, key)}
    end
  end

  @doc """
  Checks the checkbox or switch `target`: clicks it unless it is already checked, then
  waits until it reads checked. Fails if it has no checked state or stays unchecked.
  """
  @spec check(GenServer.server(), target(), keyword()) :: map()
  def check(runtime, target, opts \\ []), do: set_checked(runtime, target, true, opts)

  @doc "Unchecks `target`; as `check/3`."
  @spec uncheck(GenServer.server(), target(), keyword()) :: map()
  def uncheck(runtime, target, opts \\ []), do: set_checked(runtime, target, false, opts)

  defp set_checked(runtime, target, wanted, opts) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)
    word = if wanted, do: "checked", else: "unchecked"

    case element && element.checked do
      nil ->
        raise ArgumentError,
              "#{describe_target(element, target)} has no checked state " <>
                "(a checkbox, a switch, or accessibility_checked)"

      ^wanted ->
        aimed(element, point, model)
        |> Map.merge(%{checked: wanted, events: [], effect: no_action("already #{word}")})

      _other ->
        result =
          act(runtime, window_id, aimed(element, point, model), fn ->
            click_at(runtime, window_id, point)
          end)

        case poll(runtime, window_id, opts, &observe_same(&1, element, :checked), &(&1 == wanted)) do
          {:ok, _checked} ->
            Map.put(result, :checked, wanted)

          {:timeout, observed} ->
            raise ArgumentError,
                  "clicking #{Model.describe(element)} didn't make it #{word} " <>
                    "(it reads #{inspect(observed)}; handled #{result.effect.handled} events)"
        end
    end
  end

  defp click_at(runtime, window_id, point) do
    input!(runtime, window_id, :move, point)
    input!(runtime, window_id, :down, point, button: "left")
    input!(runtime, window_id, :up, point, button: "left")
  end

  defp describe_target(nil, target), do: Locator.describe(target)
  defp describe_target(element, _target), do: Model.describe(element)

  defp no_action(verdict),
    do: %{handled: 0, assigns_changed: [], redrawn: false, verdict: "no action: #{verdict}"}

  @doc """
  Chooses `option` (its value or its label) in the select or combobox `target`, as a
  person does with the keyboard: opens it with a click, moves to the option with the
  arrow keys and confirms with enter. Waits until it shows the option's value after.
  """
  @spec select_option(GenServer.server(), target(), String.t(), keyword()) :: map()
  def select_option(runtime, target, option, opts \\ []) when is_binary(option) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)

    unless element && element.type in [:ui_select, :ui_combobox],
      do:
        raise(
          ArgumentError,
          "#{describe_target(element, target)} is no select or combobox (ui_select, ui_combobox)"
        )

    options = Enum.map(element.attrs[:options] || [], &select_option/1)
    chosen = chosen!(element, options, option)
    aimed = Map.put(aimed(element, point, model), :selected, chosen)

    if element.value == chosen.value do
      Map.merge(aimed, %{events: [], effect: no_action("already selected")})
    else
      keys = arrow_keys(options, element.value, chosen) ++ ["enter"]

      result =
        act(runtime, window_id, aimed, fn ->
          click_at(runtime, window_id, point)
          settle_frame(runtime, window_id, @settle_ms)
          Enum.each(keys, &press_key(runtime, window_id, &1))
        end)

      value = await_value!(runtime, window_id, element, chosen.value, "select_option", opts)
      Map.put(result, :value, value)
    end
  end

  defp chosen!(element, options, option) do
    Enum.find(options, &(&1.value == option)) || Enum.find(options, &(&1.label == option)) ||
      raise ArgumentError,
            "#{Model.describe(element)} has no option #{inspect(option)}; options: " <>
              Enum.map_join(options, ", ", &"#{inspect(&1.label)} (#{&1.value})")
  end

  # From the current option (the list opens on it; on none, down reaches the first).
  defp arrow_keys(options, current, chosen) do
    to = Enum.find_index(options, &(&1 == chosen))

    case Enum.find_index(options, &(&1.value == current)) do
      nil -> List.duplicate("down", to + 1)
      from when to >= from -> List.duplicate("down", to - from)
      from -> List.duplicate("up", from - to)
    end
  end

  defp press_key(runtime, window_id, key) do
    input!(runtime, window_id, :key, {0, 0}, key: key)
    settle_frame(runtime, window_id, 30)
  end

  defp select_option(%{label: label, value: value}), do: %{label: label, value: value}
  defp select_option(%{"label" => label, "value" => value}), do: %{label: label, value: value}
  defp select_option({label, value}), do: %{label: label, value: value}
  defp select_option(value) when is_binary(value), do: %{label: value, value: value}

  @doc """
  Moves keyboard focus to `target` without clicking it (its focus handle, as the window
  system would). Fails when it can't take focus.
  """
  @spec focus(GenServer.server(), target(), keyword()) :: map()
  def focus(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, [], opts)

    unless element && element.id,
      do: raise(ArgumentError, "#{describe_target(element, target)} has no id to focus it by")

    act(runtime, window_id, aimed(element, point, model), fn ->
      case Runtime.inject_input(runtime, window_id, %{kind: "focus", x: 0, y: 0, key: element.id}) do
        :ok ->
          :ok

        {:error, _not_focusable} ->
          raise ArgumentError, "#{Model.describe(element)} can't take keyboard focus"
      end
    end)
  end

  @doc "Takes keyboard focus away from whatever has it in the window."
  @spec blur(GenServer.server(), keyword()) :: map()
  def blur(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    act(runtime, window_id, %{blurred: true}, fn -> input!(runtime, window_id, :blur, {0, 0}) end)
  end

  ## The window

  @doc "Resizes the window's content to `{width, height}` points, as dragging its edge would."
  @spec resize(GenServer.server(), {number(), number()}, keyword()) :: map()
  def resize(runtime, {width, height}, opts \\ []) do
    window_id = window_id(runtime, opts)

    result =
      act(runtime, window_id, %{requested: [width, height]}, fn ->
        input!(runtime, window_id, :resize, {width, height})
      end)

    {_x, _y, w, h} = model(runtime, window_id).viewport
    Map.put(result, :size, [w, h])
  end

  @doc "Brings the window and the application to the front with keyboard focus."
  @spec activate(GenServer.server(), keyword()) :: map()
  def activate(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)

    act(runtime, window_id, %{activated: true}, fn ->
      input!(runtime, window_id, :activate, {0, 0})
    end)
  end

  @doc """
  Asks to close the window, as its close button does: the view's
  `handle_window_event(:close_request, ...)` decides (closing by default). Returns
  whether it `closed` and the events handled.
  """
  @spec close(GenServer.server(), keyword()) :: map()
  def close(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    :ok = Runtime.subscribe(runtime)
    source = GenServer.whereis(runtime)

    try do
      case Runtime.inject_event(runtime, %{type: :window_close_request, window_id: window_id}) do
        {:ok, _} -> :ok
        {:error, reason} -> raise ArgumentError, "close failed: #{inspect(reason)}"
      end

      deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 2_000)
      closed = await_closed(runtime, window_id, deadline)
      %{window: window_id, closed: closed, events: collect(source)}
    after
      Runtime.unsubscribe(runtime)
      flush(source)
    end
  end

  defp await_closed(runtime, window_id, deadline) do
    cond do
      not Enum.any?(snapshot!(runtime).windows, &(&1.id == window_id)) -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> Process.sleep(50) && await_closed(runtime, window_id, deadline)
    end
  end

  ## Menus, file dialogs and what the app opens

  @doc """
  The application menus (`set_menus`): each `name` and its `items` (`label`, `command`,
  `shortcut`). Needs inspection on (`GPUI_INSPECT=1`).
  """
  @spec menus(GenServer.server(), keyword()) :: [map()]
  def menus(runtime, _opts \\ []), do: native_ui!(runtime, :describe).menus

  @doc """
  Chooses a menu item by its path, `["File", "Save"]` (menu name, then item label,
  case-insensitive): its command reaches the window as choosing it from the menu bar
  does. Needs inspection on.
  """
  @spec menu(GenServer.server(), [String.t()], keyword()) :: map()
  def menu(runtime, [menu_name, label], opts \\ []) do
    window_id = window_id(runtime, opts)
    menus = menus(runtime)
    same? = &(String.downcase(&1) == String.downcase(&2))

    menu =
      Enum.find(menus, &same?.(&1.name, menu_name)) ||
        raise ArgumentError,
              "no menu #{inspect(menu_name)}; menus: #{Enum.map_join(menus, ", ", &inspect(&1.name))}"

    item =
      Enum.find(menu.items, &same?.(&1.label, label)) ||
        raise ArgumentError,
              "no item #{inspect(label)} in #{menu.name}; items: " <>
                Enum.map_join(menu.items, ", ", &inspect(&1.label))

    act(runtime, window_id, %{menu: [menu.name, item.label], command: item.command}, fn ->
      case Runtime.inject_event(runtime, %{
             type: :command,
             window_id: window_id,
             event: item.command
           }) do
        {:ok, _} -> :ok
        {:error, reason} -> raise ArgumentError, "menu command failed: #{inspect(reason)}"
      end
    end)
  end

  @doc """
  Queues the answer to the application's next file dialog (`prompt_path`) while inspection
  is on: `answer` is a list of paths to choose or `:cancel`. Queue it before the action
  that opens the dialog; that dialog then doesn't open, and its view's `handle_event`
  receives the paths (or nil when cancelled). A dialog opened with nothing queued is the
  system's, which only a person can answer. An answer no dialog used stays queued for the
  next one; `:clear` drops them all. Without an answer it reports the `queued` answers.
  Returns `%{queued: [...]}`.
  """
  @spec file_chooser(GenServer.server(), [String.t()] | :cancel | :clear | nil, keyword()) ::
          map()
  def file_chooser(runtime, answer \\ nil, opts \\ [])

  def file_chooser(runtime, nil, _opts), do: Map.take(native_ui!(runtime, :describe), [:queued])

  def file_chooser(runtime, :clear, _opts),
    do: Map.take(native_ui!(runtime, :clear_answers), [:queued])

  def file_chooser(runtime, :cancel, _opts),
    do: Map.take(native_ui!(runtime, {:queue_answer, :cancel}), [:queued])

  def file_chooser(runtime, paths, _opts) when is_list(paths),
    do: Map.take(native_ui!(runtime, {:queue_answer, Enum.map(paths, &Path.expand/1)}), [:queued])

  @doc """
  What the application asked the system to open while inspection is on, oldest first
  (the last 100): `%{opened: [%{kind: :url | :path | :reveal, target: String.t()}]}` for
  `GPUI.Display.Native.open_url/2` (a URL for its handler, the browser say),
  `open_path/2` (a file or folder for its default application) and `reveal_path/2` (a
  path to show in the file manager). A headless app (`GPUI_HEADLESS=1`) hands none of
  them to the system: nothing opens on the screen, and this is how to see that it would
  have. `clear: true` also forgets them, so the next call lists only newer ones.
  """
  @spec opened(GenServer.server(), keyword()) :: %{opened: [map()]}
  def opened(runtime, opts \\ []) do
    if Keyword.get(opts, :clear, false),
      do: %{opened: native_ui!(runtime, :take_opened)},
      else: Map.take(native_ui!(runtime, :describe), [:opened])
  end

  defp native_ui!(runtime, request) do
    case Runtime.native_ui(runtime, request) do
      {:ok, result} ->
        result

      {:error, :inspection_off} ->
        raise ArgumentError,
              "menus, file dialogs and what the app opened are available only with GPUI_INSPECT=1"

      {:error, :unsupported} ->
        raise ArgumentError, "this display has no native menus, file dialogs or system opener"

      {:error, reason} ->
        raise ArgumentError, "native UI unavailable: #{inspect(reason)}"
    end
  end

  ## Clock

  @doc """
  Controls animation time, for stable screenshots and step-by-step animations:

    * `:pause` - animations hold their current frame and the text caret stops
      blinking (hidden);
    * `{:advance, ms}` - moves stopped time forward by `ms` milliseconds (pausing first if
      running), so animations show exactly that much more progress;
    * `:finish` - time stops with every finite animation (transitions, enter motion,
      a switch's slide) at its end and every repeating one (spinners, skeleton
      shimmer) at its start, the caret hidden, until `:resume`;
    * `:resume` - time runs again from where it stopped;
    * `:status` - reads the clock.

  It covers animation elements, springs, gpui-component's transitions, spinners,
  progress, scrollbar fade, notifications and the caret. `caret:` `:hide` or `:initial`
  (drawn steadily while stopped, blinking while running) overrides the action's default
  (`:hide`, `:initial` for `:resume`). The clock belongs to the native application, so
  it applies to every window. Every action but `:status` returns once the app's windows
  have drawn a frame at the new time. Returns `%{state: "running" | "paused" |
  "finished", now_ms:, caret: "hide" | "initial"}` (`now_ms` is animation time since
  the clock was first used), or `{:error, :unsupported}` on a display without a clock.
  """
  @spec clock(
          GenServer.server(),
          :pause | :resume | :finish | :status | {:advance, non_neg_integer()},
          keyword()
        ) ::
          %{state: String.t(), now_ms: non_neg_integer(), caret: String.t()}
          | {:error, :unsupported}
  def clock(runtime, action, opts \\ []) do
    case Runtime.clock(runtime, clock_request(action, Keyword.get(opts, :caret))) do
      {:ok, status} ->
        status

      {:error, :unsupported} ->
        {:error, :unsupported}

      {:error, reason} ->
        raise ArgumentError, "clock #{inspect(action)} failed: #{inspect(reason)}"
    end
  end

  defp clock_request(:status, _caret), do: :status

  defp clock_request(action, caret) when action in [:pause, :resume, :finish],
    do: {action, clock_caret(caret, action)}

  defp clock_request({:advance, ms}, caret) when is_integer(ms) and ms >= 0,
    do: {:advance, ms, clock_caret(caret, :advance)}

  defp clock_request(action, _caret),
    do:
      raise(
        ArgumentError,
        "clock action must be :pause, :resume, :finish, :status or {:advance, ms}, got: #{inspect(action)}"
      )

  defp clock_caret(nil, :resume), do: :initial
  defp clock_caret(nil, _action), do: :hide
  defp clock_caret(caret, _action) when caret in [:hide, :initial], do: caret

  defp clock_caret(caret, _action),
    do: raise(ArgumentError, "clock caret must be :hide or :initial, got: #{inspect(caret)}")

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
  @spec wait_for(GenServer.server(), String.t() | target(), keyword()) :: map()
  def wait_for(runtime, query, opts \\ []) do
    window_id = window_id(runtime, opts)
    gone? = Keyword.get(opts, :gone, false)

    observe = fn model -> {:observed, matching(model, query)} end
    done? = if gone?, do: &(&1 == []), else: &(&1 != [])

    case poll(runtime, window_id, opts, observe, done?) do
      {:ok, []} ->
        %{query: query, gone: true}

      {:ok, found} ->
        %{query: query, found: Enum.map(found, &Model.public/1)}

      {:timeout, _found} ->
        raise ArgumentError,
              "timed out waiting for #{Locator.describe(query)} to #{if gone?, do: "disappear", else: "appear"}"
    end
  end

  @doc """
  Asserts something about `target`, retrying until it holds or `:timeout` ms pass
  (default 5000). `assertion` is one of:

    * `text: pattern` - its text (a text run's, else the text inside it, else its label)
      contains `pattern` (case-insensitive), equals it with `exact: true`, or matches a
      `/regex/`;
    * `value: value` - an input's or select's value;
    * `visible: boolean`, `hidden: true` (absent counts as hidden);
    * `enabled: boolean`, `disabled: true`;
    * `checked: boolean`, `focused: boolean`;
    * `count: n` - how many elements `target` matches;
    * `assigns: path, equals: value` - the root assigns at `path` (a list of keys)
      equal `value` (`target` is ignored; pass nil);
    * `screenshot: name` - the window, or `target` when given, looks like the baseline
      image `name`, with `max_diff_pixels`, `max_diff_pixel_ratio`, `threshold`, `mask`,
      `animations`, `caret`, `update` and `dir` (see `GPUI.Inspector.Screenshot`).

  Returns `%{pass: true, observed: value}`; raises with the last observed value when it
  never held.
  """
  @spec expect(GenServer.server(), target() | nil, keyword() | map(), keyword()) :: map()
  def expect(runtime, target, assertion, opts \\ []) do
    assertion = Map.new(assertion, fn {key, value} -> {to_atom_key(key), value} end)

    if Map.has_key?(assertion, :screenshot),
      do: Screenshot.expect(runtime, target, assertion, opts),
      else: expect_state(runtime, target, assertion, opts)
  end

  defp expect_state(runtime, target, assertion, opts) do
    window_id = window_id(runtime, opts)
    exact = assertion[:exact] == true or opts[:exact] == true
    {kind, expected, observe, holds?} = expectation(runtime, target, assertion, exact)

    case poll(runtime, window_id, opts, observe, holds?) do
      {:ok, observed} ->
        %{pass: true, assertion: %{kind => expected}, observed: observed}

      {:timeout, observed} ->
        subject = if kind == :assigns, do: "assigns", else: Locator.describe(target)

        raise ArgumentError,
              "expect #{subject} #{kind} #{inspect(expected)} failed after " <>
                "#{Keyword.get(opts, :timeout, @timeout)}ms; observed #{inspect(observed)}"
    end
  end

  @assertions ~w(text value visible hidden enabled disabled checked focused count assigns)a
  @screenshot_options ~w(screenshot max_diff_pixels max_diff_pixel_ratio threshold mask
                         animations caret update dir)a

  defp to_atom_key(key) when is_atom(key), do: key

  defp to_atom_key(key) when is_binary(key) do
    Enum.find(
      @assertions ++ @screenshot_options ++ [:equals, :exact],
      &(Atom.to_string(&1) == key)
    ) ||
      raise ArgumentError,
            "unknown assertion #{inspect(key)}; use one of #{Enum.join(@assertions, ", ")}"
  end

  # `{kind, expected, observe, holds?}` for the one assertion in `assertion`.
  defp expectation(runtime, target, assertion, exact) do
    case Map.take(assertion, @assertions) |> Map.to_list() do
      [{:assigns, path}] ->
        expected = Map.fetch!(assertion, :equals)
        observe = fn _model -> {:observed, assigns_at(runtime, List.wrap(path))} end
        {:assigns, expected, observe, &(comparable(&1) == comparable(expected))}

      [{kind, expected}] ->
        {observe, holds?} = holds(kind, expected, target, exact)
        {kind, expected, observe, holds?}

      _none_or_several ->
        raise ArgumentError,
              "expect takes one assertion of #{Enum.join(@assertions, ", ")}; got #{inspect(assertion)}"
    end
  end

  defp holds(:count, count, target, _exact),
    do: {&{:observed, length(Locator.all(&1, target))}, &(&1 == count)}

  defp holds(:hidden, true, target, _exact), do: {visibility(target), &(&1 != true)}

  defp holds(:visible, visible, target, _exact),
    do: {visibility(target), &(&1 == true == visible)}

  defp holds(:disabled, true, target, _exact), do: {state(target, :enabled), &(&1 == false)}

  defp holds(:text, pattern, target, exact),
    do: {state(target, :text), &(is_binary(&1) and Locator.text?(&1, pattern, exact))}

  defp holds(:value, value, target, _exact),
    do: {state(target, :value), &(comparable(&1) == comparable(value))}

  defp holds(key, value, target, _exact) when key in [:enabled, :checked, :focused],
    do: {state(target, key), &(&1 == value)}

  defp holds(kind, expected, _target, _exact),
    do: raise(ArgumentError, "expect #{kind}: #{inspect(expected)} is no assertion")

  # Nothing matching is absent (hidden); several matching is no answer at all.
  defp visibility(target) do
    fn model ->
      case Locator.one(model, target) do
        {:ok, element} ->
          {:observed, element.visible}

        {:point, _point} ->
          raise ArgumentError, "expect needs an element, not a point"

        {:error, message} ->
          if Locator.all(model, target) == [], do: {:observed, :absent}, else: {:missing, message}
      end
    end
  end

  defp state(target, key) do
    fn model ->
      case Locator.one(model, target) do
        {:ok, element} -> {:observed, observed(element, key)}
        {:point, _point} -> raise ArgumentError, "expect needs an element, not a point"
        {:error, message} -> {:missing, message}
      end
    end
  end

  defp observed(element, :text), do: element[:text] || nonblank(element.content) || element.label
  defp observed(element, key), do: Map.get(element, key)

  defp nonblank(""), do: nil
  defp nonblank(text), do: text |> String.split() |> Enum.join(" ")

  defp assigns_at(runtime, path) do
    Enum.reduce_while(path, assigns(runtime), fn key, value ->
      case fetch_key(value, key) do
        {:ok, next} -> {:cont, next}
        :error -> {:halt, {:missing, key}}
      end
    end)
  end

  defp fetch_key(%_{} = struct, key), do: fetch_key(Map.from_struct(struct), key)

  defp fetch_key(map, key) when is_map(map) do
    candidates = [key | if(is_binary(key), do: existing_atom(key), else: [])]

    Enum.find_value(candidates, :error, fn candidate ->
      with :error <- Map.fetch(map, candidate), do: nil
    end)
  end

  defp fetch_key(list, index) when is_list(list) and is_integer(index),
    do: Enum.fetch(list, index)

  defp fetch_key(_value, _key), do: :error

  defp existing_atom(key) do
    [String.to_existing_atom(key)]
  rescue
    ArgumentError -> []
  end

  # Values as JSON carries them, so a wire assertion compares with what Elixir holds.
  defp comparable(value) when is_boolean(value) or is_nil(value), do: value
  defp comparable(value) when is_atom(value), do: Atom.to_string(value)
  defp comparable(value) when is_tuple(value), do: value |> Tuple.to_list() |> comparable()
  defp comparable(value) when is_list(value), do: Enum.map(value, &comparable/1)
  defp comparable(%_{} = value), do: value |> Map.from_struct() |> comparable()

  defp comparable(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {to_string(key), comparable(item)} end)

  defp comparable(value) when is_float(value) and value == trunc(value), do: trunc(value)
  defp comparable(value), do: value

  # Observes the window each frame until `done?` holds for what `observe` reports, or the
  # timeout passes: `{:ok, observed}` or `{:timeout, last observed}`.
  defp poll(runtime, window_id, opts, observe, done?) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, @timeout)
    poll_loop(runtime, window_id, observe, done?, deadline)
  end

  defp poll_loop(runtime, window_id, observe, done?, deadline) do
    # `{:observed, value}`, or `{:missing, why}` when there is nothing to observe yet.
    observed = observe.(model(runtime, window_id))

    cond do
      match?({:observed, _}, observed) and done?.(elem(observed, 1)) ->
        {:ok, elem(observed, 1)}

      System.monotonic_time(:millisecond) >= deadline ->
        {:timeout, elem(observed, 1)}

      true ->
        settle_frame(runtime, window_id, 50)
        poll_loop(runtime, window_id, observe, done?, deadline)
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
  each pressable with `click/3`. File dialogs are `file_chooser/3`'s.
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
  A PNG of the window, or with `target:` (any element target, as for `click/3`; scrolled
  into view first) of just that element. The window renders its last frame again
  offscreen for it, so it works
  the same on every platform and whether or not the window is covered by others.

  With a `path` the PNG is written there and `%{path:, width:, height:}` returned; with
  `nil`, `%{png: bytes, mime: "image/png", width:, height:}`. Sizes are in pixels (points
  times the window's scale).
  """
  @spec screenshot(GenServer.server(), Path.t() | nil, keyword()) :: map()
  def screenshot(runtime, path, opts \\ []) do
    %{png: png, width: width, height: height} = capture(runtime, opts)
    deliver_png(png, path, width, height)
  end

  @doc false
  # A capture for `screenshot/3` and `GPUI.Inspector.Screenshot`: the PNG, `width`,
  # `height` and `scale` of the window or of `:target`, the `window_id`, and in `masks`
  # the pixel rects `{x0, y0, x1, y1}` of the capture under every element matching one of
  # the `:mask` targets.
  @spec capture(GenServer.server(), keyword()) :: map()
  def capture(runtime, opts) do
    window_id = window_id(runtime, opts)
    {rect, model} = capture_rect(runtime, window_id, Keyword.get(opts, :target), opts)

    case Runtime.capture_window(runtime, window_id, if(rect, do: [rect: rect], else: [])) do
      {:ok, %{png: _png} = shot} ->
        scale = Map.get(shot, :scale, 1.0)
        masks = Keyword.get(opts, :mask, [])
        model = if masks != [], do: model || model(runtime, window_id)
        origin = if rect, do: {elem(rect, 0), elem(rect, 1)}, else: {0, 0}

        Map.merge(shot, %{
          scale: scale,
          window_id: window_id,
          masks: mask_rects(model, masks, origin, scale)
        })

      {:error, reason} ->
        capture_failed!(reason)
    end
  end

  # The window's rect of the element to capture (nil: the whole window), and the model
  # it was found in.
  defp capture_rect(_runtime, _window_id, nil, _opts), do: {nil, nil}

  defp capture_rect(runtime, window_id, target, opts) do
    case locate!(runtime, window_id, target, [:visible], opts) do
      {nil, _point, _model} -> raise ArgumentError, "a screenshot target is an element"
      {element, _point, model} -> {rect(element), model}
    end
  end

  defp capture_failed!(reason) do
    case reason do
      :unsupported ->
        raise ArgumentError, "this display can't take screenshots"

      :capture_not_built ->
        raise ArgumentError,
              "screenshots need a development build: this native library was compiled with " <>
                "MIX_ENV=prod or release, which leaves window capture out"

      reason ->
        raise ArgumentError, "screenshot failed: #{inspect(reason)}"
    end
  end

  # Pixels as the capture renders them: from the floor of the left/top edge to the
  # ceiling of the right/bottom one, relative to the capture's own first pixel, which is
  # the target's corner clamped into the window as the display crops it.
  defp mask_rects(model, masks, {ox, oy}, scale) do
    left = max(floor(ox * scale), 0)
    top = max(floor(oy * scale), 0)

    for mask <- masks, element <- Locator.all(model, mask) do
      {floor(element.x * scale) - left, floor(element.y * scale) - top,
       ceil((element.x + element.width) * scale) - left,
       ceil((element.y + element.height) * scale) - top}
    end
  end

  defp deliver_png(png, nil, width, height),
    do: %{png: png, mime: "image/png", width: width, height: height}

  defp deliver_png(png, path, width, height) do
    path = Path.expand(path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, png)
    %{path: path, width: width, height: height}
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

  defp bounds(element), do: Map.take(element, [:x, :y, :width, :height])

  # Waits until `target` passes `checks` (with `force: true`, until it exists) and returns
  # `{element | nil, point, model}`: the element, where to aim at it, and the window then.
  defp locate!(runtime, window_id, target, checks, opts) do
    checks = if opts[:force], do: [], else: checks
    timeout = Keyword.get(opts, :timeout, @timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    state = %{previous: nil, scrolls: 0, target: target, timeout: timeout}
    await_actionable(runtime, window_id, Locator.parse(target), checks, deadline, state)
  end

  defp await_actionable(runtime, window_id, locator, checks, deadline, state) do
    model = model(runtime, window_id)

    case actionable(model, locator, checks, state.previous) do
      {:ok, element, point} ->
        {element, point, model}

      {:scroll, area, element} when state.scrolls < @scroll_attempts ->
        scroll_step(runtime, window_id, area, element)
        state = %{state | scrolls: state.scrolls + 1, previous: nil}
        await_actionable(runtime, window_id, locator, checks, deadline, state)

      {:scroll, area, element} ->
        retry(
          runtime,
          window_id,
          locator,
          checks,
          deadline,
          state,
          :visible,
          "#{Model.describe(element)} won't scroll into view in #{Model.describe(area)}"
        )

      {:moving, previous} ->
        # Stable means unmoved across two frames: have the window draw another.
        _ = Runtime.request_frame(runtime)
        state = %{state | previous: previous}

        retry(
          runtime,
          window_id,
          locator,
          checks,
          deadline,
          state,
          :stable,
          "#{Locator.describe(state.target)} is still moving"
        )

      {:fail, check, detail} ->
        retry(runtime, window_id, locator, checks, deadline, state, check, detail)
    end
  end

  defp retry(runtime, window_id, locator, checks, deadline, state, check, detail) do
    if System.monotonic_time(:millisecond) >= deadline do
      raise ArgumentError,
            "timed out after #{state.timeout}ms waiting for #{Locator.describe(state.target)} " <>
              "to be #{check_word(check)}: #{detail}"
    else
      settle_frame(runtime, window_id, 16)
      await_actionable(runtime, window_id, locator, checks, deadline, state)
    end
  end

  defp check_word(:attached), do: "there"
  defp check_word(:visible), do: "visible"
  defp check_word(:enabled), do: "enabled"
  defp check_word(:editable), do: "editable"
  defp check_word(:stable), do: "stable"
  defp check_word(:receives), do: "the one receiving input there"

  defp actionable(model, locator, checks, previous) do
    case Locator.one(model, locator) do
      {:point, point} ->
        {:ok, nil, point}

      {:error, message} ->
        {:fail, :attached, message}

      {:ok, element} ->
        point = Locator.point(element, locator)

        Enum.find_value(checks, {:ok, element, point}, fn
          :receives -> covered(element, model, point)
          check -> failed(check, element, model, previous)
        end)
    end
  end

  # Why `element` fails `check` now, or nil when it passes.
  defp failed(:visible, element, model, _previous) do
    cond do
      area = needs_scroll(model, element) -> {:scroll, area, element}
      not element.visible -> {:fail, :visible, hidden_reason(element, model)}
      true -> nil
    end
  end

  defp failed(:enabled, element, _model, _previous),
    do: if(not element.enabled, do: {:fail, :enabled, "#{Model.describe(element)} is disabled"})

  defp failed(:editable, element, _model, _previous) do
    if element.editable != true,
      do: {:fail, :editable, "#{Model.describe(element)} is no editable text input"}
  end

  # `previous` is the frame the element was last seen in and where: it is stable once a
  # later frame has it in the same place (an animation moves it between frames, so two
  # looks at one frame prove nothing).
  defp failed(:stable, element, model, previous) do
    place = rect(element)

    case previous do
      {frame, ^place} when model.frame > frame -> nil
      {frame, ^place} -> {:moving, {frame, place}}
      _other -> {:moving, {model.frame, place}}
    end
  end

  defp covered(element, model, point) do
    if cover = Model.covering(model, element, point) do
      [x, y] = Enum.map(Tuple.to_list(point), &round/1)

      {:fail, :receives,
       "#{Model.describe(cover)} would take input at [#{x}, #{y}] instead of " <>
         Model.describe(element)}
    end
  end

  # The scrollable area to scroll when `element` isn't wholly inside it (or, taller than
  # it, isn't showing at all).
  defp needs_scroll(model, element) do
    with %{} = area <- Model.scroll_area(model, element) do
      inside? =
        element.y >= area.y - 0.5 and element.y + element.height <= area.y + area.height + 0.5 and
          element.x >= area.x - 0.5 and element.x + element.width <= area.x + area.width + 0.5

      showing? = Model.intersect(rect(element), rect(area)) != nil
      too_big? = element.height > area.height or element.width > area.width
      if not inside? and not (too_big? and showing?), do: area
    end
  end

  defp rect(element), do: {element.x, element.y, element.width, element.height}

  defp hidden_reason(element, model) do
    {_x, _y, width, height} = model.viewport

    cond do
      element.width <= 0 or element.height <= 0 ->
        "#{Model.describe(element)} has no size (#{element.width}×#{element.height})"

      Model.intersect(rect(element), model.viewport) == nil ->
        "#{Model.describe(element)} is outside the #{width}×#{height} window"

      true ->
        "#{Model.describe(element)} is clipped out of view by a container"
    end
  end

  defp scroll_step(runtime, window_id, area, element) do
    dy =
      cond do
        element.y < area.y ->
          element.y - area.y - 8

        element.y + element.height > area.y + area.height ->
          element.y + element.height - (area.y + area.height) + 8

        true ->
          0
      end

    dx =
      cond do
        element.x < area.x ->
          element.x - area.x - 8

        element.x + element.width > area.x + area.width ->
          element.x + element.width - (area.x + area.width) + 8

        true ->
          0
      end

    center = {area.x + area.width / 2, area.y + area.height / 2}
    input!(runtime, window_id, :move, center)
    input!(runtime, window_id, :scroll, center, delta_x: -dx, delta_y: -dy)
    settle_frame(runtime, window_id, @settle_ms)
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
  # draw it, and returns `result` (with what the input returned, when a map) with the
  # handled events and the effect.
  defp act(runtime, window_id, result, fun) do
    :ok = Runtime.subscribe(runtime)
    source = GenServer.whereis(runtime)
    before = effect_probe(runtime, window_id)

    try do
      returned = fun.()
      settle_frame(runtime, window_id, @settle_ms)
      events = collect(source)
      result = if is_map(returned), do: Map.merge(result, returned), else: result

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
