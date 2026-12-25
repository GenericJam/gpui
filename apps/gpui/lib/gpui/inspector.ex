defmodule GPUI.Inspector do
  @moduledoc """
  Inspects and drives a running GPUI application the way a person would, with the
  waiting a test runner does: where every element is and what state it is in, what is
  under a point, real pointer, key and text input dispatched into the window (hit
  testing, drag thresholds, drop targets and focused inputs included, whichever window
  has focus), files dropped from outside the application, the application's menus and
  file dialogs, screenshots, assertions that retry until they hold, and what each action
  changed.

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

  An element with state styles (`GPUI.StateStyle`) lists them in `states` (each state's
  Tailwind variant to what it paints: `%{"hover" => %{background: "#f1f5f9"}}`), and it
  and a `group` list the states that hold now in `interaction`: `hover`, `active`,
  `focus`, `focus-visible`, `focus-within`, and `group-hover` / `group-active` (with
  `/name` for a named group). An element a state hides (`invisible`, or `visibility:
  :hidden`), or that is inside one, is not `visible`. `hover/3`, `down/3` and `up/3`, Tab
  (`press/3`) and `focus/3` drive those states; `expect/4` asserts them with
  `interaction:`.

  They read the frame that drew the window's latest tree: right after
  `GPUI.Runtime.send_view/3` (or anything else the runtime synchronized, an event or a
  resource) returns, they wait for the window to draw what the view rendered, so they
  see it. A change the view makes later (a message sent with `send/2`, a timer, a
  task's result) isn't there yet: `wait_for/3` or `expect/4` waits for it. Each element's
  bounds are those of the frame that drew the very tree its id, role and state come
  from. A display that names the tree each frame drew (`GPUI.Display.Native`) gives that
  pair even while the view keeps changing; with another display a read during which the
  window's tree changed is made again. These raise once the `:timeout` of the action,
  `expect/4` or `wait_for/3` (5000 ms for other reads) passes without such a read: when
  the window doesn't draw (minimized, or hidden; one other windows cover draws while a
  read waits for it), or, with a display that doesn't name the trees, the window's tree
  changed during every read until then.

  ## Actions wait until they can act

  Before acting on an element target, an action waits (up to `:timeout` ms, 5000 by
  default) until it can: the target exists and, depending on the action, is visible
  (scrolled into view first when inside a scrollable area, a virtual list's item it
  doesn't draw included), stable (the same bounds two
  frames running), enabled, editable, and would itself receive input at the point aimed
  at (nothing else that handles input drawn over it, no open dialog in front of it). On
  timeout the error names the check that failed and what covers the element. `force:
  true` skips the checks.

  Actions (`click/3`, `fill/4`, `check/3`, `drag/4`, `drop_files/4`, `press/3`, `menu/3`,
  ...) return the events the application handled and an `effect`: how many events, which
  root assigns changed, and whether the window drew a new frame, so "did that do
  anything?" has an answer. `expect/4` asserts a condition, retrying until it holds.

  Layout, input and pixels come from the display (`c:GPUI.Display.inspect_layout/2`,
  `inject_input/3`, `inspect_window/2`, `capture_window/3`, `native_ui/2`; the native
  display records layout once anything asks). The app's UI scale, a simulated system
  text size and light or dark appearance, and its clipboard come from
  `c:GPUI.Display.environment/2` (`ui_scale/2`, `text_scale/2`, `appearance/2`,
  `clipboard/2`). A renderer-independent test display has a
  tree and assigns but no layout. With `GPUI_INSPECT=1` each runtime opens a local
  endpoint for `mix gpui.inspect` and agents (`GPUI.Inspector.Server`), keeps a log of
  recent `Logger` messages (`logs/1`), holds file dialogs for `file_chooser/3` and
  records what the app opens with the system for `opened/2`.

      runtime = hd(GPUI.Inspector.runtimes())
      GPUI.Inspector.fill(runtime, [role: "textbox", name: "Title"], "Invoice")
      GPUI.Inspector.click(runtime, [role: "button", name: "Save"])
      GPUI.Inspector.expect(runtime, "status", text: "Saved")
  """

  alias GPUI.Inspector.{A11y, Announcements, Drawn, Locator, Model, OSA11y, Perf, PNG, Recorder}
  alias GPUI.Inspector.Screenshot
  alias GPUI.Runtime

  @settle_ms 60
  @timeout 5_000

  # How long to look for whether a step's text belongs to a masked input. Unanswered
  # counts as masked, so a window that doesn't draw never holds a step up.
  @masking_read_ms 200
  @scroll_attempts 20
  # A held key's auto-repeat, at common desktop defaults (`xset r rate 500 30`).
  @key_repeat_delay_ms 500
  @key_repeat_interval_ms 33
  @max_key_hold_ms 60_000

  @pointer_checks [:visible, :stable, :enabled, :receives]
  @hover_checks [:visible, :stable, :receives]
  @modifiers ~w(shift alt option ctrl control cmd command super win platform primary secondary fn)
  @state_keys [
    :role,
    :name,
    :visible,
    :enabled,
    :checked,
    :selected,
    :expanded,
    :value,
    :focused,
    :editable,
    :states,
    :interaction
  ]

  @typedoc "An element id, label or text, a window point, or a selector (`GPUI.Inspector.Locator`)."
  @type target :: Locator.t()

  @doc false
  @spec modifiers() :: [String.t()]
  def modifiers, do: @modifiers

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
  The runtime's windows: `id`, `title`, `size` (its content's `[width, height]` now, in
  window points, as `layout/2` measures; without a display that knows, the template's
  `size`) and, from the display, `platform`, its `screen` bounds (points, the frame
  around the content included where the platform reports it; where the window is now,
  also after GPUI moved it, on X11 its content's top-left corner as `xwininfo` gives
  it), `scale` and whether it is `focused`; its state: `minimized` (`nil` on Wayland,
  which doesn't tell an app), `maximized`, `fullscreen` and the `display` it is on (an id
  of `displays/1`); and what the operating system knows it by:
  `handle` (the native window handle in hex: `HWND`, X11 window, Wayland surface,
  `NSView`), the process's `pid`, `dpi` (Windows: the window's; elsewhere 96 × `scale`),
  `icon` (`set`: whether it shows the application icon, the Dock on macOS; `sizes`: the
  pixel sizes of the images showing one) and `app_id` (Windows: the process's
  AppUserModelID as Windows reports it; Linux: the X11 `WM_CLASS` / Wayland `app_id` its
  identity gave it; macOS: the bundle identifier, `nil` for an unbundled app).
  """
  @spec windows(GenServer.server()) :: [map()]
  def windows(runtime) do
    for window <- snapshot!(runtime).windows do
      base = %{id: window.id, title: window[:title], size: size(window[:size])}

      case Runtime.inspect_window(runtime, window.id) do
        {:ok, info} ->
          base
          |> Map.merge(Map.take(info, [:handle, :pid, :dpi, :icon, :app_id]))
          |> Map.merge(%{
            size: content_size(info) || base.size,
            platform: info.platform,
            screen: Map.take(info, [:x, :y, :width, :height]),
            scale: info.scale,
            focused: info.focused
          })
          |> Map.merge(Map.take(info, [:minimized, :maximized, :fullscreen, :display]))

        _unsupported ->
          base
      end
    end
  end

  @doc """
  The displays the app's windows can be on, the primary one first: each `id` (a window's
  `display` in `windows/1`, and what `move_window/3` takes), its `bounds` `[x, y, width,
  height]` in the screen points `windows/1` places windows in, the `visible` part of
  them (without the menu bar, dock, taskbar or panels) and whether it is `primary`. `[]`
  on a display without native windows.
  """
  @spec displays(GenServer.server()) :: [map()]
  def displays(runtime) do
    with [%{id: id} | _] <- snapshot!(runtime).windows,
         {:ok, %{displays: displays}} <- Runtime.inspect_window(runtime, id) do
      displays
    else
      _none -> []
    end
  end

  defp size({w, h}), do: [w, h]
  defp size(other), do: other

  defp content_size(%{content_width: w, content_height: h}), do: [w, h]
  defp content_size(_info), do: nil

  @doc """
  The window's elements as laid out in the frame that drew its latest tree (containers,
  text runs, images, inputs and controls): `id` (when it has one), `index` (pre-order
  position in the tree), `tag`, `x`, `y`, `width`, `height`, paint `order` (later is
  drawn over earlier), `features` (`click`, `drag_source`, `drop_target`, `pointer`,
  `focus`, `scroll`, and `scroll_x` for an area that scrolls sideways too, as a data
  table's columns do), `role`, `name`, `label`, `text`, and state: `visible`, `enabled`,
  `checked`, `selected`, `value`, `focused`, `editable` (each when it applies), and state
  styles: `states` and `interaction` (see "Elements and their state"). A scrollable area
  (a `<scroll>`, or a list that draws only the items in view, such as
  `GPUI.UI.virtual_collection/1` or a `GPUI.UI.sidebar/1`'s groups, whose bounds are
  those of the list below its header) has `scroll`: its `offset` (how far its content is
  scrolled) and `max` (how far it can be), `[x, y]` in points, and its scrollbar's
  `thumb` `[x, y, width, height]` while one is drawn (drag it to scroll).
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

  # The window's model: its tree and the layout of the frame that drew it (`Drawn`),
  # waiting for that frame until `budget` (`Drawn.budget/1`) runs out.
  defp model(runtime, window_id, budget \\ Drawn.budget(@timeout)) do
    case drawn!(runtime, window_id, budget) do
      %{layout: nil} ->
        raise ArgumentError, "this display has no layout to inspect (not GPUI.Display.Native)"

      %{layout: layout, tree: tree} ->
        Model.build(layout, tree)
    end
  end

  # A tree the display took just now (a view message, an event, a resource) is drawn on
  # the window's next frame, and the layout is that of the last frame drawn: the read
  # waits for the frame drawing the tree it reads, so a read right after
  # `Runtime.send_view/3` (or anything else that synchronized) sees what the view rendered.
  defp drawn!(runtime, window_id, budget) do
    case Drawn.read(runtime, window_id, budget) do
      {:ok, drawn} -> drawn
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc """
  The window's rendered tree, each node with its `tag`, `id`, `text`, `label`, `events`
  (`phx-*` names and values), `drag_id` and, when laid out, `bounds`, `features` and its
  state (`role`, `name`, `visible`, `enabled`, `checked`, `selected`, `value`,
  `focused`, `editable`). Without `all: true`, nodes carrying none of those are left out
  and their children take their place. A display without layout (a test display) gives
  the tree alone; a window that hasn't drawn its latest change raises, as other reads do.
  """
  @spec tree(GenServer.server(), keyword()) :: map() | [map()]
  def tree(runtime, opts \\ []) do
    %{tree: tree, layout: layout} =
      drawn!(runtime, window_id(runtime, opts), Drawn.budget(@timeout))

    laid_out = if layout, do: Model.build(layout, tree).elements, else: []
    by_index = Map.new(laid_out, &{&1.index, &1})
    by_id = for %{id: id} = e <- laid_out, id != nil, into: %{}, do: {id, e}

    by_owner =
      laid_out
      |> Enum.filter(&is_integer(&1[:owner]))
      |> Enum.sort_by(& &1.index)
      |> Enum.group_by(& &1.owner)

    {nodes, _next} = node(tree, 0, {by_id, by_index, by_owner}, Keyword.get(opts, :all, false))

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

    parts =
      laid_out
      |> elem(2)
      |> Map.get(index, [])
      |> Enum.map(&part_node/1)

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
          children: elements ++ parts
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
  defp match({by_id, by_index, _by_owner}, id, index, same?) do
    cond do
      id && by_id[id] -> by_id[id]
      (element = by_index[index]) && element.id == id && same?.(element) -> element
      true -> nil
    end
  end

  defp part_node(part), do: compact(%{tag: part.type, label: part.label}, part)

  defp compact(node, nil), do: Map.reject(node, fn {_key, value} -> value in [nil, []] end)

  defp compact(node, element) do
    node
    |> Map.merge(%{bounds: bounds(element), features: element.features})
    |> Map.merge(Map.take(element, @state_keys))
    |> Map.reject(fn {_key, value} -> value in [nil, []] end)
  end

  @doc """
  Laid-out elements matching `query`. A string matches elements whose id, label, name or
  text contains it (case-insensitive; `#id` matches ids containing `id`): the element
  with exactly that id first, then those whose label, name or text it is, then the rest,
  each in paint order. A selector (see `GPUI.Inspector.Locator`) matches as it does for
  actions: every match, or with `nth:` only the one actions take, counted among a virtual
  list's undrawn items too, once it is drawn (`[]` until then, or when there is none).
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
    id_needle = String.replace_prefix(needle, "#", "")
    texts = &Enum.filter([&1.label, &1.name, &1[:text]], fn text -> is_binary(text) end)
    contains? = &String.contains?(String.downcase(&1), &2)

    model.elements
    |> Enum.filter(fn element ->
      (is_binary(element.id) and contains?.(element.id, id_needle)) or
        Enum.any?(texts.(element), &contains?.(&1, needle))
    end)
    |> Enum.sort_by(fn element ->
      cond do
        is_binary(element.id) and String.downcase(element.id) == id_needle -> 0
        Enum.any?(texts.(element), &(String.downcase(&1) == needle)) -> 1
        true -> 2
      end
    end)
  end

  # A selector's `nth` counts as actions count it (`resolve/3`): among every item, drawn or
  # not (a virtual list's items out of view, `Model.offstage/1`), so it names the same
  # element an action on it takes; that element only when it is drawn.
  defp matching(model, selector) do
    case Locator.parse(selector) do
      {:selector, %{nth: nth}} when is_integer(nth) ->
        everything = %{model | elements: model.elements ++ Model.offstage(model)}

        case everything |> Locator.all(selector) |> Enum.at(nth) do
          nil -> []
          element -> Enum.filter(model.elements, &(&1.index == element.index))
        end

      _point_or_all ->
        Locator.all(model, selector)
    end
  end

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
      for feature <- ~w(click drag_source drop_target file_drop pointer focus scroll),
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

  `format: :tree` returns the nodes instead (`role`, `name`, `id`, state, a select's or
  combobox's `options` as `%{label:, value:}`, `children`).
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
      _yaml -> %{snapshot: A11y.outline(nodes)}
    end
  end

  ## Accessibility checks

  @doc """
  The window's keyboard focus order, as a person pressing Tab gets it: from nothing
  focused, presses Tab (through the window's key bindings, as `press/3` does) until focus
  comes back to the first stop, then the same with Shift+Tab, and puts the focus back
  where it was (`restored`; an element without an id can't be refocused).

  Returns `%{stops: [...], reverse: [...], complete:, problems: [...], restored:}`: each
  stop's `id`, `role`, `name`, `tag`, `rect` (`[x, y, width, height]`) and `visible`, and
  what is wrong (`GPUI.Inspector.A11y.tab_report/3`): a `trap` (Tab doesn't move focus
  off an element, or cycles in a region without coming back), `incomplete` (no way back
  in `:max` presses), a `hidden` stop (no size, outside the window or clipped), focus
  `lost` to nothing, an `unidentified` stop (a control without an id, or a part of one
  the layout doesn't record), a `double` stop (Tab stays on a control for more than one
  press: it holds inner stops) and a `reverse` order that isn't Tab's reversed.

  With a modal dialog open the walk starts inside it, on its first control with an id
  (else where focus is), instead of from nothing focused, which would release the
  dialog's focus trap; the report then names the `modal` and its order begins at that
  control.

  Options: `:max` presses each way (default 50), `reverse: false` to skip Shift+Tab.
  The presses reach the application as a person's would (its focus and key handlers
  run).
  """
  @spec tab_order(GenServer.server(), keyword()) :: map()
  def tab_order(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    before = model(runtime, window_id)
    previous = A11y.focused(before)
    modal = A11y.modal(before)
    start = walk_start(modal)
    max = max(Keyword.get(opts, :max, 50), 1)
    reverse? = Keyword.get(opts, :reverse, true)

    {forward, reverse} =
      try do
        forward = tab_walk(runtime, window_id, "tab", max, start)
        {forward, if(reverse?, do: tab_walk(runtime, window_id, "shift-tab", max, start))}
      rescue
        error in ArgumentError ->
          _ = restore_focus(runtime, window_id, previous)
          reraise error, __STACKTRACE__
      end

    restored = restore_focus(runtime, window_id, previous)
    report = A11y.tab_report(forward, reverse, model(runtime, window_id), modal)
    report = if reverse?, do: report, else: Map.delete(report, :reverse)
    Map.put(report, :restored, restored)
  end

  # Where a walk starts: from nothing focused; with a modal dialog open, from inside it
  # (its first control with an id, else wherever focus is), since taking focus away would
  # let go of the focus trap that keeps Tab inside the dialog.
  defp walk_start(nil), do: :blur
  defp walk_start(%{start: %{id: id}}), do: {:focus, id}
  defp walk_start(_modal), do: :keep

  # Presses `key` from `start` until the walk comes back to a stop it saw, or `max`
  # times: the focus after each press (`A11y.focused/1`), in order.
  defp tab_walk(runtime, window_id, key, max, start) do
    case start do
      :blur ->
        input!(runtime, window_id, :blur, {0, 0})

      # A control that can't be focused by its id: from wherever focus is in the dialog.
      {:focus, id} ->
        focus_by_id(runtime, window_id, id)

      :keep ->
        :ok
    end

    settle_frame(runtime, window_id, @settle_ms)

    1..max
    |> Enum.reduce_while([], fn _press, steps ->
      input!(runtime, window_id, :key, {0, 0}, key: key)
      settle_frame(runtime, window_id, @settle_ms)
      steps = [A11y.focused(model(runtime, window_id)) | steps]
      if A11y.walk_over?(steps), do: {:halt, steps}, else: {:cont, steps}
    end)
    |> Enum.reverse()
  end

  defp restore_focus(runtime, window_id, {:element, %{id: id}}) when is_binary(id) do
    restored = focus_by_id(runtime, window_id, id) == :ok
    settle_frame(runtime, window_id, @settle_ms)
    restored
  end

  defp restore_focus(runtime, window_id, :none) do
    input!(runtime, window_id, :blur, {0, 0})
    settle_frame(runtime, window_id, @settle_ms)
    true
  end

  defp restore_focus(_runtime, _window_id, _unidentified), do: false

  # Moves keyboard focus to the element registered under `id`, as the window system would.
  defp focus_by_id(runtime, window_id, id),
    do: Runtime.inject_input(runtime, window_id, %{kind: "focus", x: 0, y: 0, key: id})

  @doc """
  Checks the window for accessibility problems and returns the findings, each with its
  `rule`, `severity`, `element` (`id`, `role`, `name`, `tag`, `rect`), `message` and
  `fix` (`GPUI.Inspector.A11y` lists the rules): controls without an accessible name,
  inputs without a label, images without a text alternative, click handlers without a
  role, roles without their state, duplicate ids, controls Tab doesn't reach, focus
  traps, hidden Tab stops, and text below WCAG AA contrast (4.5:1, 3:1 for large text).

  Contrast comes from the text color, size and weight and the background colors the
  native layout records (`source: "style"`); where those can't tell (an image, a
  gradient or a component's own painting under the text, or no background at all) it is
  measured in a capture of the window (`source: "pixels"`, development builds), else
  listed under `contrast.unchecked`. The keyboard rules walk the Tab order
  (`tab_order/2`), pressing Tab as a person would.

  Options: `rules:` only these rule ids, `exclude:` all but these, `within:` a target to
  limit the findings to, `pixels: false` never to capture. Returns `%{findings: [...],
  counts: %{"error" => n, "warning" => n}, rules:, contrast: %{style:, pixels:,
  unchecked:}}` (and `tab_order` when walked).
  """
  @spec a11y_audit(GenServer.server(), keyword()) :: map()
  def a11y_audit(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)
    rules = A11y.select_rules(opts[:rules], opts[:exclude])

    tab_order =
      if A11y.keyboard?(rules),
        do: tab_order(runtime, window: window_id, reverse: "focus_order" in rules)

    model = model(runtime, window_id)

    within =
      case opts[:within] do
        nil -> nil
        target -> within!(model, target)
      end

    image = if Keyword.get(opts, :pixels, true), do: fn -> capture_image(runtime, window_id) end

    model
    |> A11y.audit(rules, within: within, tab_order: tab_order, image: image)
    |> then(&if(tab_order, do: Map.put(&1, :tab_order, tab_order), else: &1))
  end

  defp within!(model, target) do
    case Locator.one(model, target) do
      {:ok, element} -> element
      {:point, _point} -> raise ArgumentError, "within: needs an element, not a point"
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp capture_image(runtime, window_id) do
    case Runtime.capture_window(runtime, window_id) do
      {:ok, %{png: png} = shot} ->
        {:ok, %{image: PNG.decode!(png), scale: Map.get(shot, :scale, 1.0)}}

      {:error, :capture_not_built} ->
        {:error, "a release build has no window capture"}

      {:error, {:capture_unavailable, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  @doc """
  The window as the operating system's accessibility API gives it to screen readers,
  compared with `aria_snapshot/2` (`GPUI.Inspector.OSA11y`). UI Automation on Windows,
  NSAccessibility on macOS, AT-SPI on Linux; other platforms raise until their reader
  lands.

  `aria_snapshot/2` reads roles, names and states from the layout. This reads what
  Narrator, NVDA or Orca get, from GPUI's AccessKit tree through the platform, and lists
  where the two disagree: nodes one side doesn't have, roles, names, descriptions,
  values, states and live settings that differ, nodes read at another place, and
  keyboard focus on another node (compared only while the window is the foreground one;
  a headless window never is). It reads names and roles as the platform exposes them,
  not as a screen reader phrases them.

  Reading turns the app's accessibility on, as a screen reader does: a window that last
  drew with it off is drawn again first, and it stays on. On Linux, AccessKit exposes the
  app only while the session's AT-SPI `ScreenReaderEnabled` is on, a setting of the whole
  desktop that a screen reader turns on; with it off, this raises and says how to turn it
  on in a session of its own.

  Returns `%{platform:, api:, window:, snapshot:, differences: [...], counts: %{kind =>
  n}, compared: %{inspector:, os:, paired:}, focus: %{compared:, reason:}}`, `snapshot`
  the platform's tree in `aria_snapshot/2`'s outline; `format: :tree` gives its `nodes`
  instead, each with the platform's own role (`native`) and its `rect`.

  The expected tree includes off-screen live regions (not CSS-hidden regions) and
  compares a select's displayed label rather than its backing value. The ordinary
  `aria_snapshot/2` remains a visible outline with application-valued choices.
  """
  @spec os_a11y(GenServer.server(), keyword()) :: map()
  def os_a11y(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)

    os =
      case Runtime.os_accessibility(runtime, window_id) do
        {:ok, read} ->
          OSA11y.read(read)

        {:error, {:unsupported, reason}} ->
          raise ArgumentError, "os_a11y: #{reason}"

        {:error, :unsupported} ->
          raise ArgumentError, "os_a11y: this display has no operating system window to read"

        {:error, reason} ->
          raise ArgumentError, "os_a11y: #{inspect(reason)}"
      end

    model = model(runtime, window_id)
    nodes = Model.aria(model, 0, include_live_regions: true)
    OSA11y.report(os, nodes, opts)
  end

  @doc """
  What a screen reader would have announced from the application's live regions
  (`accessibility_live`, the `status` role) since recording started: each with `seq`,
  `time`, `politeness`, `text`, `previous`, `window`, `id` and `role`, oldest first
  (`GPUI.Inspector.Announcements`). Recording runs continuously from the inspector
  endpoint's start (`GPUI_INSPECT=1`), else from the first call. Options: `since:` a
  `mark` from an earlier call (only newer ones), `clear: true` forgets them once returned,
  `:window`. Returns `%{announcements: [...], mark: seq}`.
  """
  @spec announcements(GenServer.server(), keyword()) :: map()
  def announcements(runtime, opts \\ []),
    do: Announcements.list(runtime, Keyword.take(opts, [:since, :clear, :window]))

  ## Acting

  @doc """
  Clicks `target`: moves the pointer to its centre, presses and releases. Waits until it
  is visible, stable, enabled and receives the click. Options: `:modifiers` (any of
  `shift`, `alt`/`option`, `ctrl`/`control`, `cmd`/`command`/`super`/`win`/`platform`,
  `primary`/`secondary`, `fn`), `:button` (`"left"`, `"right"`, `"middle"`),
  `:click_count`, `:timeout`, `:force`.

  On a select, combobox, tabs, or radio group, `option:` (its label or value) chooses
  that option in one step, as `select_option/4` does. On a select or combobox, a click
  without `option:` only opens the list: the effect's verdict then says to pass
  `option:`. An open select's options (role `option`), tabs (role `tab`), and radio
  options (role `radio`) are in the layout too: `click` one as any other element.
  """
  @spec click(GenServer.server(), target(), keyword()) :: map()
  def click(runtime, target, opts \\ []) do
    case Keyword.pop(opts, :option) do
      {nil, opts} -> press_click(runtime, target, opts)
      {option, opts} -> select_option(runtime, target, option, opts)
    end
  end

  defp press_click(runtime, target, opts) do
    {result, _element} = click_element(runtime, target, opts)
    result
  end

  defp click_element(runtime, target, opts) do
    window_id = window_id(runtime, opts)
    press = press_opts(opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)
    clicks = max(Keyword.get(opts, :click_count, 1), 1)

    result =
      runtime
      |> act(window_id, aimed(element, point, model), fn ->
        input!(runtime, window_id, :move, point)

        for count <- 1..clicks do
          input!(runtime, window_id, :down, point, [clicks: count] ++ press)
          input!(runtime, window_id, :up, point, [clicks: count] ++ press)
        end
      end)
      |> opened_select(element)

    {result, element}
  end

  # Opening a select changes nothing in the app: say how to choose in it.
  defp opened_select(%{events: [], effect: effect} = result, %{type: type} = element)
       when type in [:ui_select, :ui_combobox] do
    hint =
      "; a click only opens #{Model.describe(element)}: click it with option: LABEL " <>
        "(--option) or use select_option to choose one"

    %{result | effect: %{effect | verdict: effect.verdict <> hint}}
  end

  defp opened_select(result, _element), do: result

  @doc "Double-clicks `target` (a second press and release with click count 2); as `click/3`."
  @spec dblclick(GenServer.server(), target(), keyword()) :: map()
  def dblclick(runtime, target, opts \\ []),
    do: click(runtime, target, Keyword.put(opts, :click_count, 2))

  @doc "Moves the pointer over `target`, once it is visible, stable and would receive it."
  @spec hover(GenServer.server(), target(), keyword()) :: map()
  def hover(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    hover = modifier_opt(opts)
    {element, point, model} = locate!(runtime, window_id, target, @hover_checks, opts)

    act(runtime, window_id, aimed(element, point, model), fn ->
      input!(runtime, window_id, :move, point, hover)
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
    [
      button: Keyword.get(opts, :button, "left"),
      modifiers: validate_modifiers!(Keyword.get(opts, :modifiers, []))
    ]
  end

  defp modifier_opt(opts) do
    case Keyword.fetch(opts, :modifiers) do
      {:ok, mods} -> [modifiers: validate_modifiers!(mods)]
      :error -> []
    end
  end

  @doc """
  Presses at `from`, moves to `to` in `:steps` moves (default 12, a frame apart) and
  releases. Returns an `outcome`: where it dropped, or why not (no drag source under the
  press, never over a drop target, or released over something that is no drop target).

  When `to` is out of view in a scrollable area that also holds `from` (two rows of one
  list), scrolling it into view first would scroll `from` away. So the drag starts at
  `from` and, with the button held, the wheel scrolls the area under the pointer until
  `to` is in view, as a person does (a virtual list first scrolls to an item it doesn't
  draw yet), before moving there and releasing; `scrolled` gives
  the area, its new `offset`, `max` and how far it `moved`. Should `from` move anyway
  while `to` is brought into view, the press aims at where it is now, or the drag fails
  saying where it went. If anything fails while the button is held, it is released
  outside the window, so no drag is left behind and nothing takes a drop.
  """
  @spec drag(GenServer.server(), target(), target(), keyword()) :: map()
  def drag(runtime, from, to, opts \\ []) do
    window_id = window_id(runtime, opts)
    {source, start, model} = locate!(runtime, window_id, from, @hover_checks, opts)
    steps = max(Keyword.get(opts, :steps, 12), 1)

    case shared_scroll_area(model, source, to) do
      nil ->
        {_target, finish, now} = locate!(runtime, window_id, to, [:visible, :stable], opts)
        {start, model} = source_now!(now, source, from, to) || {start, model}

        result =
          act(runtime, window_id, %{from: Tuple.to_list(start), to: Tuple.to_list(finish)}, fn ->
            input!(runtime, window_id, :move, start)

            holding(runtime, window_id, fn ->
              input!(runtime, window_id, :down, start, button: "left")
              glide(runtime, window_id, start, finish, steps)
              input!(runtime, window_id, :up, finish, button: "left")
            end)
          end)

        drag_result(runtime, window_id, result, hit(model, start), finish)

      area ->
        scrolling_drag(runtime, window_id, {source, start, model, area}, to, steps, opts)
    end
  end

  # The scrollable area `to` must be scrolled in to come into view (a virtual list's item
  # it doesn't draw included), when that area holds `source` too (scrolling it moves both).
  defp shared_scroll_area(_model, nil, _to), do: nil

  defp shared_scroll_area(model, source, to) do
    with {:scroll, area, _target} <- actionable(model, Locator.parse(to), [:visible], nil),
         true <- area.index in source.ancestors or Model.scroll_area(model, source) == area do
      area
    else
      _not_shared -> nil
    end
  rescue
    # A malformed `to`: locating it says so.
    ArgumentError -> nil
  end

  # Where `source` is in `now`, after `to` was located (scrolled into view, perhaps):
  # nil when it hasn't moved, `{point, now}` when it moved and still takes the press.
  defp source_now!(_now, nil, _from, _to), do: nil

  # Tree positions change when the app adds or removes elements before the source: an
  # element is the same source when it has the source's id, else when `from` still names
  # it at the same place. Where in it `from` aims (`position`) still holds.
  defp source_now!(now, source, from, to) do
    locator = same_source(source, Locator.parse(from))
    brought = "when #{Locator.describe(Locator.parse(to))} was brought into view"

    case Locator.one(now, locator) do
      {:ok, %{} = element} ->
        if same_place?(element, source),
          do: nil,
          else: moved_source!(now, locator, source, brought)

      _gone ->
        raise ArgumentError, "no drag: #{Model.describe(source)} went away #{brought}"
    end
  end

  defp same_source(%{id: id}, {:selector, %{position: position}}) when is_binary(id),
    do: Locator.parse(%{test_id: id, position: position})

  defp same_source(%{id: id}, _from) when is_binary(id), do: Locator.parse(%{test_id: id})
  defp same_source(_source, from), do: from

  defp same_place?(a, b) do
    a
    |> rect()
    |> Tuple.to_list()
    |> Enum.zip(Tuple.to_list(rect(b)))
    |> Enum.all?(fn {p, q} -> abs(p - q) <= 0.5 end)
  end

  defp moved_source!(now, locator, source, brought) do
    case actionable(now, locator, [:visible, :receives], nil) do
      {:ok, _element, point} ->
        {point, now}

      {:scroll, area, _element} ->
        raise ArgumentError,
              "no drag: #{Model.describe(source)} scrolled out of view in " <>
                "#{Model.describe(area)} #{brought}"

      {:fail, _check, detail} ->
        raise ArgumentError, "no drag: #{Model.describe(source)} moved #{brought}: #{detail}"
    end
  end

  # Presses at `start`, then with the button held scrolls `area` until `to` is in view,
  # moves to it and releases.
  defp scrolling_drag(runtime, window_id, {source, start, model, area}, to, steps, opts) do
    {x0, y0} = start
    locator = Locator.parse(to)
    # Past the drag threshold, toward `to`, so the source has taken the drag before
    # anything under the pointer scrolls.
    nudge = {x0, y0 + if(target_below?(model, locator, source), do: 6, else: -6)}

    result =
      act(runtime, window_id, %{from: Tuple.to_list(start)}, fn ->
        input!(runtime, window_id, :move, start)
        input!(runtime, window_id, :down, start, button: "left")

        holding(runtime, window_id, fn ->
          glide(runtime, window_id, start, nudge, 2)
          {pointer, now} = scroll_held(runtime, window_id, locator, nudge, 0)
          {_target, finish, _model} = locate!(runtime, window_id, to, [:visible, :stable], opts)
          glide(runtime, window_id, pointer, finish, steps)
          input!(runtime, window_id, :up, finish, button: "left")
          moved = Enum.find(now.elements, &(&1.index == area.index))

          if area[:scroll] && moved[:scroll],
            do: %{to: Tuple.to_list(finish), scrolled: scrolled(area, moved.scroll)},
            else: %{to: Tuple.to_list(finish)}
        end)
      end)

    drag_result(runtime, window_id, result, hit(model, start), List.to_tuple(result.to))
  end

  # An item a virtual list doesn't draw has no place yet: its position in the tree says.
  defp target_below?(model, locator, source) do
    case resolve(model, locator, [:visible]) do
      {:ok, %{reveal: _} = target} -> target.index > source.index
      {:ok, target} -> target.y > source.y
      _unknown -> true
    end
  end

  # Scrolls with the button held until the element `locator` names needs no scrolling:
  # the wheel turns at `pointer` (over the area, else at its centre); a virtual list's
  # item it doesn't draw is scrolled to first. `{pointer, model}` then.
  defp scroll_held(runtime, window_id, locator, pointer, turns) do
    model = model(runtime, window_id)

    case actionable(model, locator, [:visible], nil) do
      {:scroll, area, target} when turns >= @scroll_attempts ->
        raise ArgumentError,
              "#{Model.describe(target)} won't scroll into view in #{Model.describe(area)} " <>
                "while the drag holds the button (#{turns} turns)"

      {:scroll, area, %{reveal: _} = target} ->
        scroll_step(runtime, window_id, model, area, target)
        scroll_held(runtime, window_id, locator, pointer, turns + 1)

      {:scroll, area, target} ->
        at = if within_area?(pointer, area), do: pointer, else: Model.center(area)
        if at != pointer, do: input!(runtime, window_id, :move, at, button: "left")
        {dx, dy} = scroll_delta(area, target)
        input!(runtime, window_id, :scroll, at, delta_x: -dx, delta_y: -dy)
        settle_frame(runtime, window_id, @settle_ms)
        scroll_held(runtime, window_id, locator, at, turns + 1)

      # In view, or not to be had (locating it says why).
      _scrolled ->
        {pointer, model}
    end
  end

  # Runs `fun` with the button held; if it fails, the button is released outside the
  # window, where nothing takes a drop, before the error goes on.
  defp holding(runtime, window_id, fun) do
    fun.()
  catch
    kind, reason ->
      release_outside(runtime, window_id)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp release_outside(runtime, window_id) do
    for kind <- ["move", "up"],
        do: Runtime.inject_input(runtime, window_id, %{kind: kind, x: -1, y: -1, button: "left"})
  catch
    # The runtime is gone with its display.
    :exit, _reason -> :ok
  end

  # Moves with the button held from `from` to `to` in `steps` moves, a frame apart.
  defp glide(runtime, window_id, {x0, y0}, {x1, y1}, steps) do
    for step <- 1..steps do
      point = {x0 + (x1 - x0) * step / steps, y0 + (y1 - y0) * step / steps}
      input!(runtime, window_id, :move, point, button: "left")
      settle_frame(runtime, window_id, 16)
    end
  end

  defp drag_result(runtime, window_id, result, start_hit, finish) do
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
  Drops files from outside the application onto `target`, as dragging them from Finder,
  Explorer or a file manager does: the drag enters the window at the edge nearest the
  target carrying `paths`, moves to it in `:steps` moves (default 12, a frame apart, so
  drop targets show their drag-over state) and is released there, or with `cancel: true`
  leaves the window without dropping. Waits for the target as `hover/3` does.

  `paths` are expanded against the application's working directory and must exist: a
  drag from the system carries only existing files and folders. Returns an `outcome`:
  the drop target that took the files, or why none did (released over something that is
  no drop target, a drop target without a `phx-drop` handler, or one that refused them),
  and `end_hit`, what was under the release point when it was released. If anything
  fails on the way (a handler closing the window, say), the files leave the window before
  the error is raised, so no drag is left behind.
  """
  @spec drop_files(GenServer.server(), target(), [Path.t()] | Path.t(), keyword()) :: map()
  def drop_files(runtime, target, paths, opts \\ []) do
    paths = dragged_paths!(paths)
    window_id = window_id(runtime, opts)
    {_element, point, model} = locate!(runtime, window_id, target, @hover_checks, opts)
    entry = window_edge(model.viewport, point)
    steps = max(Keyword.get(opts, :steps, 12), 1)
    cancel? = Keyword.get(opts, :cancel, false) == true
    aimed = %{paths: paths, from: Tuple.to_list(entry), to: Tuple.to_list(point)}

    result =
      act(runtime, window_id, aimed, fn ->
        input!(runtime, window_id, :file_enter, entry, paths: paths)
        drag_files(runtime, window_id, {entry, point}, steps, cancel?)
      end)

    {zone, result} = Map.pop(result, :zone)
    Map.put(result, :outcome, file_drop_outcome(result.events, zone, result.end_hit, cancel?))
  end

  # Moves the entered drag to `point` and drops it there (or leaves), returning what was
  # under `point` just before the release: the app's drag handlers may have moved or
  # replaced the target meanwhile. Whatever fails on the way, the drag leaves the window
  # before the error goes on (for a window that has gone, the display ends the drag).
  defp drag_files(runtime, window_id, {{x0, y0}, {x1, y1} = point}, steps, cancel?) do
    for step <- 1..steps do
      at = {x0 + (x1 - x0) * step / steps, y0 + (y1 - y0) * step / steps}
      input!(runtime, window_id, :file_move, at)
      settle_frame(runtime, window_id, 16)
    end

    settle_frame(runtime, window_id, @settle_ms)
    model = model(runtime, window_id)
    input!(runtime, window_id, if(cancel?, do: :file_exit, else: :file_drop), point)

    %{
      end_hit: hit(model, point),
      zone: model |> Model.stack(point) |> Enum.find(&("file_drop" in &1.features))
    }
  catch
    kind, reason ->
      leave_window(runtime, window_id)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp leave_window(runtime, window_id) do
    Runtime.inject_input(runtime, window_id, %{kind: "file_exit", x: 0, y: 0})
  catch
    # The runtime is gone with its display.
    :exit, _reason -> :ok
  end

  defp dragged_paths!(paths) do
    paths = paths |> List.wrap() |> Enum.map(&Path.expand(to_string(&1)))

    case {paths, Enum.reject(paths, &File.exists?/1)} do
      {[], _missing} ->
        raise ArgumentError, "drop_files needs at least one path"

      {paths, []} ->
        paths

      {_paths, missing} ->
        listed = Enum.join(missing, ", ")

        raise ArgumentError,
              "no such file or directory: #{listed} (a drag from the system carries only " <>
                "existing files)"
    end
  end

  # Where a drag from outside the window enters it: the point of its edge nearest `point`.
  defp window_edge({_x, _y, width, height}, {x, y}) do
    [{x, {0.0, y}}, {width - x, {width - 1.0, y}}, {y, {x, 0.0}}, {height - y, {x, height - 1.0}}]
    |> Enum.min_by(&elem(&1, 0))
    |> elem(1)
  end

  defp file_drop_outcome(events, zone, end_hit, cancel?) do
    dropped = Enum.find(events, &(&1[:type] == :drop))
    over = if zone, do: " (it was over drop target #{name(zone)})", else: ""

    cond do
      dropped ->
        "dropped on #{dropped.value.target_id}"

      cancel? ->
        "cancelled: the files left the window without a drop#{over}"

      zone == nil ->
        "no drop: released over #{end_hit.top || "no laid-out element"}, " <>
          "which is no drop target for files"

      zone.attrs[:"phx-drop"] in [nil, ""] ->
        "no drop: drop target #{name(zone)} has no phx-drop handler"

      true ->
        "rejected: drop target #{name(zone)} took no drop (it refuses more than 64 paths, " <>
          "a path over 4 KiB, over 256 KiB of paths in all, or one that isn't valid UTF-8)"
    end
  end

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
    press = Keyword.take(opts, [:button]) ++ modifier_opt(opts)
    {element, point, model} = locate!(runtime, window_id, target, [], opts)

    act(runtime, window_id, aimed(element, point, model), fn ->
      if kind != :move,
        do: input!(runtime, window_id, :move, point, Keyword.take(press, [:button]))

      input!(runtime, window_id, kind, point, press)
    end)
  end

  @doc """
  Scrolls by `{dx, dy}` points with the pointer over `target` (positive `dy` scrolls down).
  `modifiers:` are held while the wheel turns: with `["primary"]` (or `["ctrl"]`) the
  wheel zooms a pan/zoom viewport (`GPUI.UI.pan_zoom/1`) around the pointer, in for a
  negative `dy`, as Ctrl or Cmd with the wheel does; without, it pans it.

  Over a scrollable area (a `<scroll>`, a virtual list or a sidebar; see the `scroll` of
  `layout/2`'s elements) it
  checks where the wheel took it: `scrolled` gives its `target`, `offset`, `max` and how
  far it `moved` (`[0, 0]` when it was already at that end). It raises when the area
  could scroll that way but its offset didn't follow: it didn't move, or not by
  `{dx, dy}` (as far as its content goes).
  """
  @spec scroll(GenServer.server(), target(), {number(), number()}, keyword()) :: map()
  def scroll(runtime, target, {dx, dy}, opts \\ []) do
    modifiers = validate_modifiers!(Keyword.get(opts, :modifiers, []))

    wheel(runtime, target, {dx, dy}, opts, %{}, fn window_id, point ->
      input!(runtime, window_id, :move, point)
      input!(runtime, window_id, :scroll, point, delta_x: -dx, delta_y: -dy, modifiers: modifiers)
    end)
  end

  # Scrolls what is under `target` by `{dx, dy}` (positive `dy` scrolls down) through
  # `send`, and checks where it took the scroll areas there (`scrolled!`).
  defp wheel(runtime, target, {dx, dy}, opts, result, send) do
    window_id = window_id(runtime, opts)
    {_element, point, model} = locate!(runtime, window_id, target, [], opts)

    # The areas the wheel reaches, innermost first: a pan/zoom viewport takes it first.
    areas =
      model
      |> Model.stack(point)
      |> Enum.take_while(&("pan_zoom" not in &1.features))
      |> Enum.filter(& &1[:scroll])

    result =
      act(runtime, window_id, Map.put(result, :point, Tuple.to_list(point)), fn ->
        send.(window_id, point)
      end)

    if areas == [] or {dx, dy} == {0, 0} do
      result
    else
      now = Map.new(model(runtime, window_id).elements, &{&1.index, &1})
      Map.put(result, :scrolled, scrolled!(areas, now, {dx, dy}))
    end
  end

  @doc """
  Swipes two fingers across a trackpad over `target`, as the platforms report the gesture:
  a scroll that starts, moves in `:steps` steps (default 5, a frame apart) and ends, the
  content following the fingers (natural scrolling). `direction` is where the fingers go:
  `:left` pages a sideways scroll area or carousel to the right (as `scroll` with a
  positive `dx`), `:up` scrolls down. `:distance` is how far, in points (default 200).
  A `<scroll>` or `GPUI.UI.pan_zoom/1` follows it as it follows a wheel; returns what
  `scroll/4` does.

  A swipe that pages between documents (back and forward) isn't a scroll: macOS reports
  it (three fingers, or one on a Magic Mouse) as a press of a navigation mouse button,
  which templates have no handler for.
  """
  @spec swipe(GenServer.server(), target(), :left | :right | :up | :down, keyword()) :: map()
  def swipe(runtime, target, direction, opts \\ []) do
    distance = Keyword.get(opts, :distance, 200)
    steps = max(Keyword.get(opts, :steps, 5), 1)
    {dx, dy} = swipe_scroll!(direction, distance)
    step = [delta_x: -dx / steps, delta_y: -dy / steps]

    wheel(runtime, target, {dx, dy}, opts, %{direction: direction}, fn window_id, point ->
      input!(runtime, window_id, :move, point)
      input!(runtime, window_id, :scroll, point, key: "start")

      for _step <- 1..steps do
        input!(runtime, window_id, :scroll, point, [key: "move"] ++ step)
        settle_frame(runtime, window_id, 16)
      end

      input!(runtime, window_id, :scroll, point, key: "end")
    end)
  end

  # The scroll a swipe of the fingers `direction` makes: the content goes with them.
  defp swipe_scroll!(direction, distance)
       when direction in [:left, :right, :up, :down] and is_number(distance) and distance > 0 do
    case direction do
      :left -> {distance, 0}
      :right -> {-distance, 0}
      :up -> {0, distance}
      :down -> {0, -distance}
    end
  end

  defp swipe_scroll!(direction, distance),
    do:
      raise(
        ArgumentError,
        "swipe needs a direction (:left, :right, :up or :down) and a distance above 0, got: " <>
          "#{inspect(direction)}, #{inspect(distance)}"
      )

  @doc """
  Presses `target` and holds it for `:duration` milliseconds (default 800) before letting
  go, as a person's long press (press and hold) does: the app gets the press, then the
  release after the hold, so a `phx-pointer` container hears `:down` and, `:duration`
  later, `:up`, and a click lands on the release. With `touch: true` it is a finger held
  on a touch screen instead; GPUI recognizes taps and pans from touches but not long
  presses, so the app gets that as a tap (a click) when the finger lifts.

  Returns the result of an action with `held_ms`.
  """
  @spec long_press(GenServer.server(), target(), keyword()) :: map()
  def long_press(runtime, target, opts \\ []) do
    duration = Keyword.get(opts, :duration, 800)

    unless is_integer(duration) and duration >= 0,
      do: raise(ArgumentError, "long_press needs a duration in ms, got: #{inspect(duration)}")

    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)
    result = Map.put(aimed(element, point, model), :held_ms, duration)

    act(runtime, window_id, result, fn ->
      if Keyword.get(opts, :touch, false) do
        input!(runtime, window_id, :touch, point, key: "start", clicks: 1)
        Process.sleep(duration)
        input!(runtime, window_id, :touch, point, key: "end", clicks: 1)
      else
        input!(runtime, window_id, :move, point)
        input!(runtime, window_id, :down, point, button: "left")
        Process.sleep(duration)
        input!(runtime, window_id, :up, point, button: "left")
      end
    end)
  end

  @doc """
  Touches `target` with a finger on a touch screen, as the platform reports touches; GPUI
  makes a tap of a touch that stays put (a click on `target`) and a pan of one that moves
  (a scroll of what is under where it started, the content following the finger). `by:
  {dx, dy}` moves the finger that many points in `:steps` steps (default 10, a frame
  apart) before it lifts, once it stopped (so the pan doesn't fling); `hold:` keeps it
  down that many milliseconds first. A finger moving up (`by: {0, -200}`) scrolls down.

  Returns the result of an action and, after a pan over a scrollable area, `scrolled` as
  `scroll/4` does.
  """
  @spec touch(GenServer.server(), target(), keyword()) :: map()
  def touch(runtime, target, opts \\ []) do
    {dx, dy} = Keyword.get(opts, :by, {0, 0})
    steps = max(Keyword.get(opts, :steps, 10), 1)
    hold = Keyword.get(opts, :hold, 0)

    wheel(runtime, target, {-dx, -dy}, opts, %{}, fn window_id, {x, y} = point ->
      input!(runtime, window_id, :touch, point, key: "start", clicks: 1)
      if hold > 0, do: Process.sleep(hold)

      if {dx, dy} != {0, 0} do
        for step <- 1..steps do
          at = {x + dx * step / steps, y + dy * step / steps}
          input!(runtime, window_id, :touch, at, key: "move", clicks: 1)
          settle_frame(runtime, window_id, 16)
        end

        # Lifted once it stopped: GPUI flings a pan the finger leaves moving.
        Process.sleep(60)
      end

      input!(runtime, window_id, :touch, {x + dx, y + dy}, key: "end", clicks: 1)
    end)
  end

  # Where the wheel took the areas under the pointer: the innermost one that moved must be
  # where the delta takes it, and one that didn't move must have had no room to. How far
  # it can scroll is as it is after the turn: a virtual list measures the items it brings
  # into view as it goes.
  defp scrolled!(areas, now, {dx, dy}) do
    outcomes =
      for area <- areas, %{scroll: %{} = after_scroll} <- [now[area.index]] do
        {area, after_scroll, destination(area, after_scroll.max, {dx, dy})}
      end

    moved = Enum.find(outcomes, fn {area, now, _to} -> now.offset != area.scroll.offset end)
    stuck = Enum.find(outcomes, fn {area, _now, to} -> not near?(area.scroll.offset, to) end)

    case {moved, stuck, outcomes} do
      {{area, now, expected}, _stuck, _outcomes} ->
        unless near?(now.offset, expected) do
          raise ArgumentError,
                "scrolling #{Model.describe(area)} by #{inspect([dx, dy])} from " <>
                  "#{inspect(area.scroll.offset)} took it to #{inspect(now.offset)}, " <>
                  "not #{inspect(expected)} (it scrolls up to #{inspect(now.max)})"
        end

        scrolled(area, now)

      {nil, {area, now, expected}, _outcomes} ->
        raise ArgumentError,
              "scrolling #{Model.describe(area)} by #{inspect([dx, dy])} left it at " <>
                "#{inspect(now.offset)}; it should have reached #{inspect(expected)}"

      {nil, nil, [{area, now, _expected} | _rest]} ->
        scrolled(area, now)

      {nil, nil, []} ->
        nil
    end
  end

  # Where a turn of the wheel takes `area`. An area that scrolls sideways too (`scroll_x`: a
  # data table's columns) moves along the turn's larger axis; a `<scroll>` scrolls
  # vertically only, and a sideways turn scrolls it too.
  defp destination(%{scroll: %{offset: [x, y]}} = area, [max_x, max_y], {dx, dy}) do
    cond do
      "scroll_x" not in area.features -> [x, clamp(y + if(dy == 0, do: dx, else: dy), max_y)]
      abs(dx) > abs(dy) -> [clamp(x + dx, max_x), y]
      true -> [x, clamp(y + dy, max_y)]
    end
  end

  defp scrolled(area, now) do
    %{
      target: Model.describe(area),
      offset: now.offset,
      max: now.max,
      moved: Enum.zip_with(now.offset, area.scroll.offset, &(&1 - &2))
    }
  end

  defp clamp(value, max), do: value |> max(0) |> min(max)

  defp near?(offsets, expected),
    do: offsets |> Enum.zip_with(expected, &(abs(&1 - &2) <= 1)) |> Enum.all?()

  @doc """
  Pinches on `target` as two fingers on a trackpad do, magnifying by `factor` (2.0 doubles
  the size, 0.5 halves it) around the pointer: the pinch starts, changes in `:steps`
  steps (default 1, a frame apart) and ends, or with `cancel: true` is cancelled after its
  steps, which puts a pan/zoom viewport (`GPUI.UI.pan_zoom/1`) back where the pinch
  started. Aim at a point of the content to zoom around it: `[x, y]` is a target.

  `factor` may also be a list: the magnification of each step in turn (`[2.0, 0.5]`
  spreads the fingers, then brings them back), as a recorded pinch replays. A viewport
  that reaches its largest or smallest zoom stops there during a step, so a pinch that
  turns back at a limit ends elsewhere than one by the product of its steps.

  Returns the result of an action and, when the target is a pan/zoom viewport, its view
  after the pinch (`pan_zoom`).
  """
  @spec pinch(GenServer.server(), target(), number() | [number()], keyword()) :: map()
  def pinch(runtime, target, factor, opts \\ []) do
    moves = pinch_moves!(factor, max(Keyword.get(opts, :steps, 1), 1))
    window_id = window_id(runtime, opts)
    held = [modifiers: validate_modifiers!(Keyword.get(opts, :modifiers, []))]
    {element, point, model} = locate!(runtime, window_id, target, @hover_checks, opts)
    last = if Keyword.get(opts, :cancel, false) == true, do: "cancel", else: "end"

    runtime
    |> act(window_id, Map.put(aimed(element, point, model), :factor, factor), fn ->
      input!(runtime, window_id, :move, point)
      input!(runtime, window_id, :pinch, point, [key: "start", delta_x: 0] ++ held)

      for move <- moves do
        input!(runtime, window_id, :pinch, point, [key: "move", delta_x: move - 1] ++ held)
        settle_frame(runtime, window_id, 16)
      end

      input!(runtime, window_id, :pinch, point, [key: last, delta_x: 0] ++ held)
    end)
    |> with_view(runtime, window_id, point)
  end

  # The magnification of each step of a pinch.
  defp pinch_moves!(factor, steps) when is_number(factor) and factor > 0,
    do: List.duplicate(:math.pow(factor, 1 / steps), steps)

  defp pinch_moves!([_ | _] = factors, _steps) do
    if Enum.all?(factors, &(is_number(&1) and &1 > 0)),
      do: factors,
      else: bad_pinch!(factors)
  end

  defp pinch_moves!(factor, _steps), do: bad_pinch!(factor)

  defp bad_pinch!(factor),
    do:
      raise(
        ArgumentError,
        "pinch needs a factor greater than 0 or a list of them, got: #{inspect(factor)}"
      )

  # The view of the pan/zoom viewport under `point` after an action on it.
  defp with_view(result, runtime, window_id, point) do
    model = model(runtime, window_id)

    case model |> Model.stack(point) |> Enum.find(& &1[:pan_zoom]) do
      nil -> result
      viewport -> Map.put(result, :pan_zoom, viewport.pan_zoom)
    end
  end

  @doc """
  Scrolls the scrollable areas holding `target` until it is in view; returns its bounds,
  whether it is `visible` and, inside a scrollable area that reports it, `scrolled`: that
  area's `target`, `offset` and `max`. A target in an item a virtual list doesn't draw
  (far out of view, so not in the layout), or in a sidebar's group it doesn't draw, is
  reached too: the list scrolls to that item first.
  """
  @spec scroll_to(GenServer.server(), target(), keyword()) :: map()
  def scroll_to(runtime, target, opts \\ []) do
    window_id = window_id(runtime, opts)
    {element, _point, model} = locate!(runtime, window_id, target, [:visible], opts)
    result = %{target: Model.describe(element), bounds: bounds(element), visible: element.visible}

    case Model.scroll_area(model, element) do
      %{scroll: %{offset: offset, max: max}} = area ->
        Map.put(result, :scrolled, %{target: Model.describe(area), offset: offset, max: max})

      _none ->
        result
    end
  end

  @doc ~S"""
  Presses a keystroke (`"enter"`, `"down"`, `"shift-tab"`, `"ctrl-s"`, `"cmd-s"`,
  `"primary-s"`) through the window's key bindings and focused input. Options:
  `target:` focuses that element first (as `focus/3`); `modifiers:` adds held modifiers
  (`["shift", "primary"]`).

  `hold: ms` or `repeat: n` holds the key down before releasing it, with the operating
  system's auto-repeat: the key goes down, repeats (key downs a held key sends,
  `KeyDownEvent::is_held`) after #{@key_repeat_delay_ms} ms and then every
  #{@key_repeat_interval_ms} ms (`xset r rate #{@key_repeat_delay_ms} 30`), and comes up
  `ms` after it went down, or one repeat interval after the `n`th repeat. A window
  shortcut's `repeat:` (`GPUI.Command`) and a view's `phx-keydown` see what they see
  when a person holds the key. The result gives the `repeats` sent and `held_ms`. One
  press holds a key for at most #{div(@max_key_hold_ms, 1000)} s.

  A hold can span several presses of the key, with other steps (a click, another
  window's or modifier's keystroke) between them, as the recorder writes a person's
  hold: `release: false` leaves the key down, ending the press at its last repeat (at
  once with none), and a press with `held: true` goes on with the key down, without a
  key down of its own: its repeats every #{@key_repeat_interval_ms} ms from its start
  (`repeat: n` and `hold: ms` count from there), then the release (`held: true` alone
  only releases the key) unless it too has `release: false`. A repeat stays a repeat
  across the steps: a `repeat: false` shortcut runs once for the whole hold.

  A shortcut (a keystroke with Ctrl, Cmd or the platform's primary modifier) that changed
  the clipboard says so in its effect: a text field copies without telling the app, so
  its verdict is `"copied to the clipboard"` rather than `"no effect: nothing handled"`.

  Tab and Shift+Tab say where focus went: `focused` is the element that has it
  (`button "Save" #save`), `"nothing"`, or `"unrecorded"` for something the layout
  doesn't record.
  """
  @spec press(GenServer.server(), String.t(), keyword()) :: map()
  def press(runtime, keystroke, opts \\ []) when is_binary(keystroke) do
    held = held_key!(opts)
    window_id = window_id(runtime, opts)
    keystroke = keystroke(Keyword.get(opts, :modifiers, []), keystroke)
    text_key? = text_producing_key?(keystroke)

    focused_element =
      if target = opts[:target] do
        {_result, element} = focus_element(runtime, target, Keyword.put(opts, :window, window_id))
        element
      end

    masking =
      cond do
        not text_key? ->
          :plain

        focused_element != nil ->
          element_masking_value(focused_element, opts[:target])

        true ->
          focus_masking(runtime, window_id, @masking_read_ms)
      end

    masked? = masking != :plain
    secret_field = if text_key?, do: :key
    clipboard? = keystroke =~ ~r/(^|-)(ctrl|cmd|super|secondary|platform)-/

    result =
      act(
        runtime,
        window_id,
        %{key: keystroke},
        fn -> press_key(runtime, window_id, keystroke, held) end,
        clipboard: clipboard?,
        masked: masked?,
        secret_field: secret_field
      )

    if keystroke |> String.split("-") |> List.last() == "tab",
      do: Map.put(result, :focused, focused_name(model(runtime, window_id))),
      else: result
  end

  defp focused_name(model) do
    case A11y.focused(model) do
      {:element, element} -> Model.describe(element)
      :unidentified -> "unrecorded"
      :none -> "nothing"
    end
  end

  # Plain: pressed and released. Held: down, the OS's auto-repeat, up.
  defp press_key(runtime, window_id, keystroke, nil),
    do: input!(runtime, window_id, :key, {0, 0}, key: keystroke)

  defp press_key(runtime, window_id, keystroke, held) do
    if held.down, do: input!(runtime, window_id, :key_down, {0, 0}, key: keystroke)
    started = System.monotonic_time(:millisecond)

    for repeat <- 0..(held.repeats - 1)//1 do
      sleep_until(started + held.delay + repeat * @key_repeat_interval_ms)
      input!(runtime, window_id, :key_repeat, {0, 0}, key: keystroke)
    end

    sleep_until(started + held.held_ms)
    if held.release, do: input!(runtime, window_id, :key_up, {0, 0}, key: keystroke)
    %{repeats: held.repeats, held_ms: held.held_ms}
  end

  defp sleep_until(deadline),
    do: Process.sleep(max(deadline - System.monotonic_time(:millisecond), 0))

  # How a held key is pressed, nil for a plain press: whether it goes `down` (not when
  # `held:` continues an earlier press's hold), its `repeats` the first `delay` ms after
  # the press starts and then one every interval, how long the press lasts, and whether
  # the key comes up at its end.
  defp held_key!(opts) do
    {held, release} = {Keyword.get(opts, :held, false), Keyword.get(opts, :release, true)}

    unless is_boolean(held) and is_boolean(release) do
      raise ArgumentError,
            "press takes held: and release: as booleans; " <>
              "got held: #{inspect(held)}, release: #{inspect(release)}"
    end

    delay = if held, do: @key_repeat_interval_ms, else: @key_repeat_delay_ms
    max_repeats = max_key_repeats(held)

    case {opts[:hold], opts[:repeat]} do
      {nil, nil} when not held and release ->
        nil

      {nil, nil} ->
        held_key(held, release, delay, 0)

      {hold, nil} when is_integer(hold) and hold > 0 and hold <= @max_key_hold_ms ->
        repeats = if hold < delay, do: 0, else: div(hold - delay, @key_repeat_interval_ms) + 1
        %{held_key(held, release, delay, repeats) | held_ms: hold}

      {nil, repeats} when is_integer(repeats) and repeats >= 0 and repeats <= max_repeats ->
        held_key(held, release, delay, repeats)

      {hold, repeats} ->
        raise ArgumentError,
              "press holds a key with hold: MS (1..#{@max_key_hold_ms}) or repeat: N " <>
                "(auto-repeats, within #{@max_key_hold_ms} ms), not both; " <>
                "got hold: #{inspect(hold)}, repeat: #{inspect(repeats)}"
    end
  end

  defp held_key(held, release, delay, repeats) do
    %{
      down: not held,
      delay: delay,
      repeats: repeats,
      held_ms: held_ms(held, release, delay, repeats),
      release: release
    }
  end

  # Left down, the press ends at its last repeat; going on, a release alone is at once.
  defp held_ms(_held, false, _delay, 0), do: 0
  defp held_ms(_held, false, delay, repeats), do: delay + (repeats - 1) * @key_repeat_interval_ms
  defp held_ms(true, true, _delay, 0), do: 0
  defp held_ms(_held, true, delay, repeats), do: delay + repeats * @key_repeat_interval_ms

  @doc false
  # The most auto-repeats one press holds a key for: `held` when it continues an earlier
  # press's hold (`held: true`). The recorder splits longer holds.
  @spec max_key_repeats(boolean()) :: pos_integer()
  def max_key_repeats(held) do
    delay = if held, do: @key_repeat_interval_ms, else: @key_repeat_delay_ms
    div(@max_key_hold_ms - delay, @key_repeat_interval_ms)
  end

  defp keystroke(modifiers, key) do
    names = modifiers |> validate_modifiers!() |> Enum.map(&keystroke_modifier/1)
    {inline_mods, base_key} = split_keystroke(key)
    inline_names = Enum.map(inline_mods, &keystroke_modifier/1)
    Enum.join(names ++ inline_names ++ [base_key], "-")
  end

  defp keystroke_modifier("primary"), do: "secondary"
  defp keystroke_modifier("control"), do: "ctrl"
  defp keystroke_modifier("option"), do: "alt"
  defp keystroke_modifier("command"), do: "cmd"
  defp keystroke_modifier("platform"), do: "cmd"
  defp keystroke_modifier(other), do: other

  defp validate_modifiers!(modifiers) when is_list(modifiers) do
    Enum.map(modifiers, fn modifier ->
      name = modifier |> to_string() |> String.downcase()

      if name in @modifiers do
        name
      else
        raise ArgumentError,
              "unknown modifier #{inspect(modifier)}; use any of #{Enum.join(@modifiers, ", ")}"
      end
    end)
  end

  defp validate_modifiers!(other) do
    raise ArgumentError,
          "modifiers must be a list of #{Enum.join(@modifiers, ", ")}; got #{inspect(other)}"
  end

  @doc """
  Types `text` into the focused input, a keystroke per character as a keyboard would.
  With `into: target` it clicks `target` first to focus it.
  """
  @spec type(GenServer.server(), String.t(), keyword()) :: map()
  def type(runtime, text, opts \\ []) when is_binary(text) do
    window_id = window_id(runtime, opts)
    secret_step? = Keyword.get(opts, :masked, false) == true

    masking =
      case opts[:into] do
        nil ->
          focus_masking(runtime, window_id, @masking_read_ms)

        target ->
          {_clicked, element} =
            click_element(runtime, target, Keyword.put(opts, :window, window_id))

          element_masking_value(element, target)
      end

    masked? = secret_step? or masking != :plain

    act(
      runtime,
      window_id,
      %{typed: text},
      fn ->
        type_characters(runtime, window_id, text)
      end,
      masked: masked?,
      secret_field: :typed
    )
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
    secret_step? = Keyword.get(opts, :masked, false) == true
    masked? = element[:masked] == true or secret_step?

    result =
      act(
        runtime,
        window_id,
        Map.put(aimed(element, point, model), :filled, text),
        fn ->
          focus_for_typing(runtime, window_id, element, point)
          input!(runtime, window_id, :key, {0, 0}, key: "secondary-a")
          settle_frame(runtime, window_id, 30)

          if text == "",
            do: input!(runtime, window_id, :key, {0, 0}, key: "backspace"),
            else: type_characters(runtime, window_id, text)
        end,
        masked: masked?,
        secret_field: :filled
      )

    case {element[:masked] == true, element.value} do
      {true, _value} ->
        result

      {false, nil} ->
        result

      {false, _reports_its_value} ->
        value = await_value!(runtime, window_id, element, text, "fill", opts)
        if masked? or result[:masked] == true, do: result, else: Map.put(result, :value, value)
    end
  end

  @doc "Empties the input `target`; as `fill(runtime, target, \"\")`."
  @spec clear(GenServer.server(), target(), keyword()) :: map()
  def clear(runtime, target, opts \\ []), do: fill(runtime, target, "", opts)

  @dead_keys %{
    "´" => "\u0301",
    "`" => "\u0300",
    "^" => "\u0302",
    "¨" => "\u0308",
    "~" => "\u0303",
    "˚" => "\u030A",
    "¸" => "\u0327",
    "ˇ" => "\u030C",
    "¯" => "\u0304",
    "˘" => "\u0306",
    "˙" => "\u0307",
    "˝" => "\u030B",
    "˛" => "\u0328"
  }

  @doc ~S"""
  Composes text in the input `target` as a platform's input method (IME) does while a
  person types Japanese, Chinese or Korean, or an accent with a dead key: through the
  input handler of the focused input the operating system's input method edits, the same
  on macOS, Windows and Linux and headless. No input method of the system is involved.

    * `compose(runtime, target, "にほん")` shows `text` marked (being composed, drawn
      underlined) in place of the text marked so far, or of the selection when nothing is
      marked; again with other text updates it. `selection: {start, end}` (graphemes of
      `text`) selects part of it, as an input method shows the clause it converts; the
      caret is at its end otherwise.
    * `compose(runtime, target, "日本", commit: true)` puts `text` in place of the marked
      text, ending the composition, as choosing a candidate does (with nothing marked it
      is inserted at the selection, as an input method committing at once).
      `compose(runtime, target, nil, commit: true)` commits the marked text as it is.
    * `compose(runtime, target, nil, cancel: true)` removes the marked text and ends the
      composition, as Escape in an input method does.
    * `compose(runtime, target, "´e", dead_keys: true)` presses `text`'s characters as
      keys, each accent among them (`´` `` ` `` `^` `¨` `~` `˚` `¸` `ˇ` `¯` `˘` `˙` `˝`
      `˛`) a dead key: it shows marked until the next key, which commits the character
      they compose (`é`). A space commits the accent alone; a key the accent doesn't
      compose with commits both (`´q`); other keys are typed. An accent last stays marked.

  The input shows the marked text while it is composed and its `value` includes it, but
  the view isn't told: `phx-change` fires when the composition ends, with the text it
  left, as LiveView does in a browser; a cancelled one sends none. A view that re-renders
  meanwhile with the value it last had keeps the composition. Waits until the target is
  visible and enabled, focusing it first (an element without a text input, such as a
  `text_surface`, is checked by the window: with nothing focused that takes text it
  fails with `no_text_input`); returns the result of an action with the input's `value`
  afterwards, when it reports one.
  """
  @spec compose(GenServer.server(), target(), String.t() | nil, keyword()) :: map()
  def compose(runtime, target, text, opts \\ []) do
    window_id = window_id(runtime, opts)
    secret_step? = Keyword.get(opts, :masked, false) == true
    {element, point, model} = locate!(runtime, window_id, target, [:visible, :enabled], opts)
    masked? = element[:masked] == true or secret_step?
    edits = composition!(text, opts, masked?)

    result =
      act(
        runtime,
        window_id,
        Map.put(aimed(element, point, model), :composed, text),
        fn ->
          focus_for_typing(runtime, window_id, element, point)
          # The input method reaches the input focused when the window last drew.
          settle_frame(runtime, window_id, 30)

          for {kind, edit} <- edits do
            input!(runtime, window_id, kind, {0, 0}, edit)
            settle_frame(runtime, window_id, 30)
          end
        end,
        masked: masked?,
        secret_field: :composed
      )

    case {masked? or result[:masked] == true,
          element.value && same(model(runtime, window_id), element)} do
      {false, %{value: value}} -> Map.put(result, :value, value)
      _no_value -> result
    end
  end

  # The input method's edits `compose/4` makes, as injected inputs.
  defp composition!(text, opts, masked?) do
    modes = for mode <- [:commit, :cancel, :dead_keys], Keyword.get(opts, mode) == true, do: mode

    case {text, modes, opts[:selection]} do
      {text, [], selection} when is_binary(text) ->
        [{:compose_mark, marked(text, selection, masked?)}]

      {text, [:commit], nil} when is_binary(text) ->
        [{:compose_commit, key: text}]

      {nil, [:commit], nil} ->
        [{:compose_keep, []}]

      {nil, [:cancel], nil} ->
        [{:compose_cancel, []}]

      {text, [:dead_keys], nil} when is_binary(text) ->
        dead_key_edits(text)

      _other ->
        shown_text = if masked? and is_binary(text), do: "[masked]", else: inspect(text)

        raise ArgumentError,
              "compose takes text to mark (with an optional selection:), text or nil with " <>
                "commit: true, nil with cancel: true, or keys with dead_keys: true; got " <>
                "#{shown_text} with #{inspect(Keyword.take(opts, [:commit, :cancel, :dead_keys, :selection]))}"
    end
  end

  # Marked text with its selection (graphemes of `text`, the caret at its end by default)
  # in the UTF-16 code units input methods count.
  defp marked(text, selection, masked?) do
    length = String.length(text)

    {first, last} =
      case selection do
        nil ->
          {length, length}

        [first, last] ->
          {first, last}

        {first, last} ->
          {first, last}

        other ->
          raise ArgumentError, "compose's selection is {start, end}, got: #{inspect(other)}"
      end

    unless is_integer(first) and is_integer(last) and 0 <= first and first <= last and
             last <= length do
      shown_text = if masked?, do: "[masked]", else: inspect(text)

      raise ArgumentError,
            "compose's selection #{inspect({first, last})} is not within " <>
              "#{shown_text} (0..#{length})"
    end

    units = &(text |> String.slice(0, &1) |> utf16_length())
    [key: text, delta_x: units.(first), delta_y: units.(last)]
  end

  defp utf16_length(text),
    do: text |> :unicode.characters_to_binary(:utf8, :utf16) |> byte_size() |> div(2)

  # Keys pressed in turn, accents among them dead keys (see `compose/4`). An accent last
  # stays marked.
  defp dead_key_edits(text) do
    text
    |> String.graphemes()
    |> Enum.reduce({[], nil}, fn key, {edits, accent} ->
      dead? = Map.has_key?(@dead_keys, key)

      cond do
        accent == nil and dead? -> {[mark_edit(key) | edits], key}
        accent == nil -> {[{:text, key: key} | edits], nil}
        key == " " -> {[commit_edit(accent) | edits], nil}
        dead? -> {[mark_edit(key), commit_edit(accent) | edits], key}
        true -> {[commit_edit(accented(key, accent)) | edits], nil}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp mark_edit(accent), do: {:compose_mark, marked(accent, nil, false)}
  defp commit_edit(text), do: {:compose_commit, key: text}

  # The one character `accent`'s dead key composes with `key`, else both.
  defp accented(key, accent) do
    case :unicode.characters_to_nfc_binary(key <> Map.fetch!(@dead_keys, accent)) do
      <<_one::utf8>> = composed -> composed
      _none -> accent <> key
    end
  end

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
        if Keyword.get(opts, :masked, false) == true do
          raise ArgumentError,
                "#{action} #{Model.describe(element)}: value did not match [masked] " <>
                  "(the application rewrote or refused the input?)"
        else
          raise ArgumentError,
                "#{action} #{Model.describe(element)}: it shows #{inspect(observed)}, not " <>
                  "#{inspect(wanted)} (the application rewrote or refused the input?)"
        end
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
    do: %{
      handled: 0,
      assigns_changed: [],
      redrawn: false,
      stub_calls: [],
      verdict: "no action: #{verdict}"
    }

  @doc """
  Chooses `option` (its value or its label) in a select, combobox, tab bar, or radio
  group `target`.

  For a select or combobox, opens it with a click, moves to the option with the arrow
  keys (which pass over disabled options) and confirms with enter. Succeeds once the
  application has handled the change: `value` is what the control shows after, which is
  the option's value unless the application kept its own (an option that starts an
  action, or a choice it refuses; the effect's verdict then says so).

  For tabs (`GPUI.UI.tabs/1`) or a radio group (`GPUI.UI.radio_group/1`), clicks that
  option directly and waits until it is selected, failing naming what is selected instead.
  Fails on a disabled option, and when no change event reached the application.
  """
  @spec select_option(GenServer.server(), target(), String.t(), keyword()) :: map()
  def select_option(runtime, target, option, opts \\ []) when is_binary(option) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, @pointer_checks, opts)

    unless element && element.type in [:ui_select, :ui_combobox, :ui_tabs, :ui_radio_group],
      do:
        raise(
          ArgumentError,
          "#{describe_target(element, target)} is no select, combobox, tabs, or radio group " <>
            "(ui_select, ui_combobox, ui_tabs, ui_radio_group)"
        )

    options = Model.options(element)
    chosen = chosen!(element, options, option)
    aimed = Map.put(aimed(element, point, model), :selected, chosen)

    cond do
      chosen[:disabled] ->
        raise ArgumentError,
              "#{Model.describe(element)}: option #{inspect(chosen.label)} " <>
                "(#{chosen.value}) is disabled and can't be chosen"

      element.value == chosen.value ->
        Map.merge(aimed, %{events: [], effect: no_action("already selected")})

      element.type in [:ui_tabs, :ui_radio_group] ->
        select_clickable_option(runtime, window_id, element, target, options, chosen, opts)

      true ->
        keys = arrow_keys(options, element.value, chosen) ++ ["enter"]

        result =
          act(runtime, window_id, aimed, fn ->
            click_at(runtime, window_id, point)
            settle_frame(runtime, window_id, @settle_ms)
            Enum.each(keys, &press_key(runtime, window_id, &1))
            # The choice's change event is handled before the action's events are read.
            _ = Runtime.drain_events(runtime)
          end)

        chosen_result(runtime, window_id, element, chosen, result, opts)
    end
  end

  defp select_clickable_option(runtime, window_id, element, target, options, chosen, opts) do
    role = if element.type == :ui_tabs, do: "tab", else: "radio"
    scope = if element.id, do: %{test_id: element.id}, else: target

    nth =
      options
      |> Enum.filter(&(&1.label == chosen.label))
      |> Enum.find_index(&(&1.value == chosen.value)) || 0

    option_target = %{role: role, name: chosen.label, exact: true, within: scope, nth: nth}

    {opt_element, opt_point, opt_model} =
      locate!(runtime, window_id, option_target, @pointer_checks, opts)

    aimed = Map.put(aimed(opt_element, opt_point, opt_model), :selected, chosen)

    result =
      act(runtime, window_id, aimed, fn ->
        click_at(runtime, window_id, opt_point)
      end)

    case poll(
           runtime,
           window_id,
           opts,
           &observe_same(&1, element, :value),
           &(&1 == chosen.value)
         ) do
      {:ok, value} ->
        Map.put(result, :value, value)

      {:timeout, observed} ->
        raise ArgumentError,
              "select_option #{Model.describe(element)}: clicking #{inspect(chosen.label)} " <>
                "didn't select it; #{describe_selected(options, observed)} is selected instead"
    end
  end

  defp describe_selected(_options, nil), do: "nothing"

  defp describe_selected(options, value) do
    case Enum.find(options, &(&1.value == value)) do
      %{label: label, value: val} -> "#{inspect(label)} (#{val})"
      nil -> inspect(value)
    end
  end

  # The application got the choice: done, whether it shows it (a value) or keeps its
  # own (an option that starts an action, or a choice it refuses).
  defp chosen_result(runtime, window_id, element, chosen, result, opts) do
    if Enum.any?(result.events, &chose?(&1, element, chosen)) do
      {_observed, shown} = observe_same(model(runtime, window_id), element, :value)
      result = Map.put(result, :value, shown)

      if shown == chosen.value,
        do: result,
        else:
          update_in(
            result.effect.verdict,
            &(&1 <>
                "; the application kept #{inspect(shown)} (an option that starts an " <>
                "action, or a choice it refuses)")
          )
    else
      case poll(
             runtime,
             window_id,
             opts,
             &observe_same(&1, element, :value),
             &(&1 == chosen.value)
           ) do
        {:ok, value} ->
          Map.put(result, :value, value)

        {:timeout, observed} ->
          raise ArgumentError,
                "select_option #{Model.describe(element)}: choosing #{inspect(chosen.label)} " <>
                  "sent the application no change event; it shows #{inspect(observed)}"
      end
    end
  end

  defp chose?(event, element, chosen) do
    event[:type] == :change and event[:value] == chosen.value and
      event[:event] == (element.attrs[:"phx-change"] || event[:event])
  end

  defp chosen!(element, options, option) do
    Enum.find(options, &(&1.value == option)) || Enum.find(options, &(&1.label == option)) ||
      raise ArgumentError,
            "#{Model.describe(element)} has no option #{inspect(option)}; options: " <>
              Enum.map_join(options, ", ", &"#{inspect(&1.label)} (#{&1.value})")
  end

  # From the current option (the list opens on it; on none, down reaches the first). The
  # arrow keys pass over disabled options: count the enabled ones.
  defp arrow_keys(options, current, chosen) do
    enabled = Enum.reject(options, & &1[:disabled])
    to = Enum.find_index(enabled, &(&1 == chosen))

    case Enum.find_index(options, &(&1.value == current)) do
      nil ->
        List.duplicate("down", to + 1)

      at ->
        # Enabled options before the current one; a disabled current one sits between.
        before = options |> Enum.take(at) |> Enum.count(&(&1[:disabled] != true))
        from = if Enum.at(options, at)[:disabled], do: before - 0.5, else: before

        if to >= from,
          do: List.duplicate("down", ceil(to - from)),
          else: List.duplicate("up", ceil(from - to))
    end
  end

  defp press_key(runtime, window_id, key) do
    input!(runtime, window_id, :key, {0, 0}, key: key)
    settle_frame(runtime, window_id, 30)
  end

  @doc """
  Moves keyboard focus to `target` without clicking it (its focus handle, as the window
  system would). Fails when it can't take focus.
  """
  @spec focus(GenServer.server(), target(), keyword()) :: map()
  def focus(runtime, target, opts \\ []) do
    {result, _element} = focus_element(runtime, target, opts)
    result
  end

  defp focus_element(runtime, target, opts) do
    window_id = window_id(runtime, opts)
    {element, point, model} = locate!(runtime, window_id, target, [], opts)

    unless element && element.id,
      do: raise(ArgumentError, "#{describe_target(element, target)} has no id to focus it by")

    result =
      act(runtime, window_id, aimed(element, point, model), fn ->
        case focus_by_id(runtime, window_id, element.id) do
          :ok ->
            :ok

          {:error, _not_focusable} ->
            raise ArgumentError, "#{Model.describe(element)} can't take keyboard focus"
        end
      end)

    {result, element}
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
    collector = start_collector(runtime)

    try do
      case Runtime.inject_event(runtime, %{type: :window_close_request, window_id: window_id}) do
        {:ok, _} -> :ok
        {:error, reason} -> raise ArgumentError, "close failed: #{inspect(reason)}"
      end

      deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 2_000)
      closed = await_closed(runtime, window_id, deadline)
      %{window: window_id, closed: closed, events: stop_collector(collector)}
    after
      stop_collector(collector)
    end
  end

  defp await_closed(runtime, window_id, deadline) do
    cond do
      not Enum.any?(snapshot!(runtime).windows, &(&1.id == window_id)) -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> Process.sleep(50) && await_closed(runtime, window_id, deadline)
    end
  end

  ## The window's state

  @doc """
  Minimizes the window, as its minimize button does (macOS: into the Dock; Windows: to
  the taskbar; Linux: the window manager iconifies it). Returns once the window system
  reports it minimized (within `:timeout`, default 5000 ms) with the window's state
  (`minimized`, `maximized`, `fullscreen`, `display`, `scale`, `screen`) and the events
  the app handled. A minimized window draws nothing: reading its layout fails saying so
  until `restore/2`. Headless the state is simulated: the window goes inactive and stops
  drawing. Wayland doesn't tell an app its window is minimized: there it returns at once
  with `minimized: nil`; X11 needs a window manager.
  """
  @spec minimize(GenServer.server(), keyword()) :: map()
  def minimize(runtime, opts \\ []),
    do: change_window_state(runtime, :minimize, "minimize", &(&1.minimized != false), opts)

  @doc """
  Restores a minimized window, as clicking it in the Dock or taskbar does; it comes back
  as it was (maximized or fullscreen too) and active. Wayland has no request for it:
  the compositor restores the window only if it honours the app's activation request.
  As `minimize/2`.
  """
  @spec restore(GenServer.server(), keyword()) :: map()
  def restore(runtime, opts \\ []),
    do: change_window_state(runtime, :restore, "restore", &(&1.minimized != true), opts)

  @doc """
  Maximizes the window, as its maximize (macOS: zoom) button does: it fills its display's
  visible area. Headless it takes that size. As `minimize/2`.
  """
  @spec maximize(GenServer.server(), keyword()) :: map()
  def maximize(runtime, opts \\ []),
    do: change_window_state(runtime, :maximize, "maximize", & &1.maximized, opts)

  @doc "Gives a maximized window its size before back. As `minimize/2`."
  @spec unmaximize(GenServer.server(), keyword()) :: map()
  def unmaximize(runtime, opts \\ []),
    do: change_window_state(runtime, :unmaximize, "unmaximize", &(not &1.maximized), opts)

  @doc """
  Makes the window fullscreen (`true`, macOS: in a Space of its own) or leaves fullscreen
  (`false`), as the platform's fullscreen control does. Headless it takes its display's
  whole size. As `minimize/2`; macOS's transition takes about a second.
  """
  @spec fullscreen(GenServer.server(), boolean(), keyword()) :: map()
  def fullscreen(runtime, on \\ true, opts \\ []) when is_boolean(on) do
    {kind, what} =
      if on, do: {:fullscreen, "fullscreen"}, else: {:exit_fullscreen, "exit_fullscreen"}

    change_window_state(runtime, kind, what, &(&1.fullscreen == on), opts)
  end

  @doc """
  Moves the window, as dragging its title bar does: its top-left corner (its frame's,
  where the platform reports one; see `windows/1`'s `screen`) to `{x, y}` screen points.
  With `display:` (an id of `displays/1`) `{x, y}` is from that display's top-left
  corner, and without `{x, y}` the window is centred in its visible area: that moves the
  window to another display. A window moved onto a display of another scale takes that
  scale. Wayland compositors don't let an app move its windows: it fails there. As
  `minimize/2`.
  """
  @spec move_window(GenServer.server(), {number(), number()} | nil, keyword()) :: map()
  def move_window(runtime, to \\ nil, opts \\ []) do
    window_id = window_id(runtime, opts)
    info = window_info!(runtime, window_id)
    {x, y} = destination!(info, to, Keyword.get(opts, :display))
    reached? = &(abs(&1.x - x) <= 2 and abs(&1.y - y) <= 2)
    change_window_state(runtime, :place, "move_window", reached?, opts, {x, y})
  end

  defp destination!(_info, {x, y}, nil) when is_number(x) and is_number(y), do: {x, y}

  defp destination!(info, to, display_id) when not is_nil(display_id) do
    display =
      Enum.find(info.displays, &(&1.id == display_id)) ||
        raise ArgumentError,
              "no display #{inspect(display_id)}; displays: " <>
                Enum.map_join(info.displays, ", ", &inspect(&1.id))

    case {to, display} do
      {{x, y}, %{bounds: [left, top | _]}} when is_number(x) and is_number(y) ->
        {left + x, top + y}

      {nil, %{visible: [left, top, width, height]}} ->
        {left + max(width - info.width, 0) / 2, top + max(height - info.height, 0) / 2}

      _invalid ->
        raise ArgumentError, "move_window needs {x, y} points, got: #{inspect(to)}"
    end
  end

  defp destination!(_info, to, nil),
    do:
      raise(
        ArgumentError,
        "move_window needs {x, y} screen points or a display, got: #{inspect(to)}"
      )

  @doc """
  The scale factor of the displays as the app sees them (`1.0` at 96 DPI, `2.0` on a Retina
  or 200 % display). Without `scale`, reads it (the window's, `:window`). A positive
  number simulates every display changing to it, as moving the windows to a display of
  that DPI does: the platform reports the new scale to each window (macOS: its backing
  scale changes; Windows: it gets `WM_DPICHANGED`; Linux: gpui_linux's windows take it),
  which lays out, rasterises and draws at it while keeping its size in points, and views
  hearing their window's state (`handle_window_event(:state, ...)`) hear the new `scale`.
  Screenshots come out at it. `:system` ends the simulation. The operating system's
  setting is never touched, and the simulation is the native application's, so every
  window in it takes it. On Wayland only a compositor with fractional scaling lets a
  window draw at a simulated scale. Returns `%{scale:, dpi:, simulated:}` once the
  windows have drawn at it.
  """
  @spec display_scale(GenServer.server(), number() | :system | nil, keyword()) :: %{
          scale: float(),
          dpi: non_neg_integer(),
          simulated: boolean()
        }
  def display_scale(runtime, scale \\ nil, opts \\ [])

  def display_scale(runtime, nil, opts),
    do: runtime |> window_info!(window_id(runtime, opts)) |> scale_status()

  def display_scale(runtime, :system, opts), do: set_display_scale(runtime, :system, 0, opts)

  def display_scale(runtime, scale, opts) when is_number(scale) and scale > 0,
    do: set_display_scale(runtime, scale, scale, opts)

  def display_scale(_runtime, scale, _opts),
    do:
      raise(
        ArgumentError,
        "display_scale must be a positive number or :system, got: #{inspect(scale)}"
      )

  # `input` is what the display is sent: the scale, or 0 to end the simulation.
  defp set_display_scale(runtime, scale, input, opts) do
    window_id = window_id(runtime, opts)
    input!(runtime, window_id, :display_scale, {input, 0})
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 5_000)

    for %{id: id} <- Runtime.windows(runtime) do
      if is_number(scale),
        do: await_window_state!(runtime, id, "display_scale", &(&1.scale == scale), deadline)

      settle(runtime, window: id)
    end

    runtime |> window_info!(window_id) |> scale_status()
  end

  defp scale_status(info),
    do: %{scale: info.scale, dpi: info.dpi, simulated: info.scale_simulated}

  # Asks the window system for a change of the window's state and waits until it reports
  # the state `reached?` holds for and the window stopped moving: the platforms make most
  # changes on a later turn of their loop and animate some (minimizing, maximizing,
  # fullscreen), and macOS ignores a fullscreen change while one is under way.
  defp change_window_state(runtime, kind, what, reached?, opts, point \\ {0, 0}) do
    window_id = window_id(runtime, opts)
    collector = start_collector(runtime)

    try do
      input!(runtime, window_id, kind, point)
      deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 5_000)
      info = await_window_state!(runtime, window_id, what, reached?, deadline)
      if info.minimized != true, do: settle_frame(runtime, window_id, @settle_ms)
      info = window_info!(runtime, window_id)

      info
      |> window_state()
      |> Map.merge(%{window: window_id, events: stop_collector(collector)})
    after
      stop_collector(collector)
    end
  end

  @window_still_reads 3

  defp await_window_state!(runtime, window_id, what, reached?, deadline, still \\ {nil, 0}) do
    info = window_info!(runtime, window_id)
    frame = Map.take(info, [:x, :y, :width, :height])

    still =
      case still do
        {^frame, reads} -> {frame, reads + 1}
        _moved -> {frame, 1}
      end

    cond do
      reached?.(info) and elem(still, 1) >= @window_still_reads ->
        info

      System.monotonic_time(:millisecond) >= deadline ->
        raise ArgumentError,
              "#{what}: the window system didn't get the window there in time (on Linux it " <>
                "needs a window manager); it is #{inspect(window_state(info))}"

      true ->
        Process.sleep(50)
        await_window_state!(runtime, window_id, what, reached?, deadline, still)
    end
  end

  defp window_info!(runtime, window_id) do
    case Runtime.inspect_window(runtime, window_id) do
      {:ok, info} ->
        info

      {:error, reason} ->
        raise ArgumentError, "the window's state is unavailable: #{inspect(reason)}"
    end
  end

  defp window_state(info) do
    info
    |> Map.take([:minimized, :maximized, :fullscreen, :display, :scale])
    |> Map.merge(%{
      screen: Map.take(info, [:x, :y, :width, :height]),
      size: content_size(info)
    })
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

  ## Stubs

  @doc """
  Controls registered dependency fakes (`GPUI.Stub`) in the running application:

    * `stub(runtime, :phone_link, with: %{"phones" => ["Pixel"]})` turns fake `:phone_link`
      on with the given scenario or value;
    * `stub(runtime, :phone_link, emit: "page_received", args: %{...})` makes the active
      fake send an event into its registered sink;
    * `stub(runtime, :phone_link, reset: true)` switches `:phone_link` off and clears its
      call log;
    * `stub(runtime, reset: true)` resets every registered stub.
  """
  @spec stub(GenServer.server(), keyword()) :: map()
  def stub(_runtime, opts) when is_list(opts) do
    if Keyword.get(opts, :reset) == true and Keyword.keys(opts) == [:reset] do
      GPUI.Stub.reset_all()
    else
      raise ArgumentError,
            "stub/2 accepts only [reset: true] to reset all stubs; pass a stub name with stub/3"
    end
  end

  @spec stub(GenServer.server(), GPUI.Stub.name(), keyword()) :: map()
  def stub(_runtime, name, opts) when is_list(opts) do
    has_with? = Keyword.has_key?(opts, :with)
    has_emit? = Keyword.has_key?(opts, :emit)
    reset? = Keyword.get(opts, :reset) == true

    case {has_with?, has_emit?, reset?} do
      {true, false, false} ->
        GPUI.Stub.enable(name, Keyword.fetch!(opts, :with))

      {false, true, false} ->
        GPUI.Stub.emit(name, Keyword.fetch!(opts, :emit), Keyword.get(opts, :args) || %{})

      {false, false, true} ->
        GPUI.Stub.reset(name)

      _other ->
        raise ArgumentError,
              "stub/3 takes exactly one of :with, :emit (with optional :args), or reset: true; " <>
                "got #{inspect(opts)}"
    end
  end

  @doc """
  Reads registered dependency stubs (`GPUI.Stub`): `%{stubs: [%{name:, doc:, scenarios:,
  active:, with:, calls:}]}`. Options: `name:` to read one stub, `clear: true` to clear
  recorded calls after reading them.
  """
  @spec stubs(GenServer.server(), keyword()) :: %{stubs: [GPUI.Stub.info()]}
  def stubs(_runtime, opts \\ []) do
    %{stubs: GPUI.Stub.list(Keyword.take(opts, [:name, :clear]))}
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

  ## Environment

  @doc """
  The app's UI scale (`GPUI.Display.Native`'s `:ui_scale`, how much bigger than written
  its templates' lengths are). Without `scale`, reads it. A positive number sets it and
  `:system` makes it follow the system's text size from then on (a number stops
  following). Every window lays out again at the new scale and its root view hears
  `handle_info({:ui_scale, scale}, assigns)`. Returns `%{ui_scale:, system:}` (`system:
  true` while it follows the system's text size), after a change once the app is quiet
  and drawn.
  """
  @spec ui_scale(GenServer.server(), number() | :system | nil) :: %{
          ui_scale: float(),
          system: boolean()
        }
  def ui_scale(runtime, scale \\ nil)
  def ui_scale(runtime, nil), do: environment!(runtime, :ui_scale)

  def ui_scale(runtime, :system), do: change_environment!(runtime, {:ui_scale, :system})

  def ui_scale(runtime, scale) when is_number(scale) and scale > 0,
    do: change_environment!(runtime, {:ui_scale, scale})

  def ui_scale(_runtime, scale),
    do:
      raise(
        ArgumentError,
        "ui_scale must be a positive number or :system, got: #{inspect(scale)}"
      )

  @doc """
  The system's text size setting as the app reads it (`GPUI.Display.Native.system_text_scale/0`,
  `1.0` at the default size). Without `scale`, reads it. A positive number simulates the
  user changing the setting to it: an app following the setting (`ui_scale: :system`)
  reacts exactly as to the real change, laying out again at the new scale with its root
  views hearing `{:ui_scale, scale}`. `:system` ends the simulation, which reads as a
  change back to the real setting. The operating system's setting is never touched. The
  simulation is the native application's, so every display in it that follows the system
  sees it. Returns `%{text_scale:, simulated:, ui_scale:, system:}` (the last two are
  this app's UI scale, as `ui_scale/2`), after a change once the app is quiet and drawn.

  An app whose UI scale doesn't follow the system (`system: false`, a fixed `ui_scale`)
  draws nothing differently at any text size, so the result then has a
  `note` saying so: change its own scale with `ui_scale/2` instead.
  """
  @spec text_scale(GenServer.server(), number() | :system | nil) :: %{
          required(:text_scale) => float(),
          required(:simulated) => boolean(),
          required(:ui_scale) => float(),
          required(:system) => boolean(),
          optional(:note) => String.t()
        }
  def text_scale(runtime, scale \\ nil)

  def text_scale(runtime, nil) do
    runtime
    |> environment!(:text_scale)
    |> Map.merge(environment!(runtime, :ui_scale))
    |> text_scale_note()
  end

  def text_scale(runtime, :system) do
    change_environment!(runtime, {:text_scale, :system})
    text_scale(runtime)
  end

  def text_scale(runtime, scale) when is_number(scale) and scale > 0 do
    change_environment!(runtime, {:text_scale, scale})
    text_scale(runtime)
  end

  def text_scale(_runtime, scale),
    do:
      raise(
        ArgumentError,
        "text_scale must be a positive number or :system, got: #{inspect(scale)}"
      )

  defp text_scale_note(%{system: false} = result),
    do:
      Map.put(
        result,
        :note,
        "this app's ui_scale isn't :system, so it doesn't follow the system's text size: " <>
          "text_scale changes nothing it draws; use ui_scale to change its scale"
      )

  defp text_scale_note(result), do: result

  @doc """
  The light or dark appearance the app's windows report. Without `mode`, reads it.
  `:light` or `:dark` makes every window report it as if the user had switched the
  system's appearance: views exporting `handle_window_event/3` hear `:appearance` with the
  new value, and what follows it (a theme the view picks, say) follows. `:system` reports
  the system's again. The operating system's setting is never touched, and the window
  frame the system draws keeps the system's look. Returns `%{appearance: :light | :dark,
  simulated:}`, after a change once the app is quiet and drawn.
  """
  @spec appearance(GenServer.server(), :light | :dark | :system | nil) :: %{
          appearance: :light | :dark,
          simulated: boolean()
        }
  def appearance(runtime, mode \\ nil)
  def appearance(runtime, nil), do: environment!(runtime, :appearance)

  def appearance(runtime, mode) when mode in [:light, :dark, :system],
    do: change_environment!(runtime, {:appearance, mode})

  def appearance(_runtime, mode),
    do:
      raise(
        ArgumentError,
        "appearance must be :light, :dark or :system, got: #{inspect(mode)}"
      )

  @doc """
  The app's clipboard: `:get` reads its text, `{:set, text}` puts `text` on it (as
  copying does: the app's paste, Cmd/Ctrl+V, takes it), `:clear` empties it. Returns
  `%{text: text}`, the text it holds after, `nil` when it holds none. Headless, the
  clipboard is the process's own; otherwise it is the system's, shared with other apps.
  """
  @spec clipboard(GenServer.server(), :get | :clear | {:set, String.t()}) :: %{
          text: String.t() | nil
        }
  def clipboard(runtime, request \\ :get)

  def clipboard(runtime, request) when request in [:get, :clear],
    do: environment!(runtime, {:clipboard, request})

  def clipboard(runtime, {:set, text} = request) when is_binary(text),
    do: environment!(runtime, {:clipboard, request})

  def clipboard(_runtime, request),
    do:
      raise(
        ArgumentError,
        "clipboard takes :get, :clear or {:set, text}, got: #{inspect(request)}"
      )

  # What the change sends the app (UI scale and appearance events) is handled, and every
  # window is quiet and drawn, before the result is returned.
  defp change_environment!(runtime, request) do
    result = environment!(runtime, request)
    _ = Runtime.drain_events(runtime)
    for %{id: id} <- Runtime.windows(runtime), do: settle(runtime, window: id)
    result
  end

  defp environment!(runtime, request) do
    case Runtime.environment(runtime, request) do
      {:ok, result} ->
        result

      {:error, :unsupported} ->
        raise ArgumentError, "this display has no UI scale, appearance or clipboard control"

      {:error, reason} ->
        raise ArgumentError, "#{inspect(request)} failed: #{inspect(reason)}"
    end
  end

  ## Recording a person's session

  @doc """
  Starts recording what a person does in the app's windows with the real mouse and
  keyboard into a flow (`GPUI.Inspector.Recorder`): clicks, double and right clicks,
  drags, wheel turns, typing (one `fill` per input with the text it ended up showing,
  `type` elsewhere), other keys (`press`), choices in selects (`select_option`), files
  dragged in (`drop_files`) and answers to system file dialogs (`file_chooser`, queued
  before the action that opened the dialog). Targets are the element's `#id`, else its
  role and name, else its text. Input the inspector itself sends is not recorded.

  Options: `:path` (the flow is written there as it grows, and on `record_stop/1`),
  `:name` (the flow's), `:window` (only this window), `:stable_targets` (an element whose
  id looks generated, `GPUI.Inspector.Locator.generated_id?/1`, is named by its role and
  name, text or their `nth` instead, for an app whose ids change from run to run).
  Returns the recorder; fails when the app runs headless (its windows get no real input).
  """
  @spec record_start(GenServer.server(), keyword()) :: {:ok, pid()} | {:error, String.t()}
  def record_start(runtime, opts \\ []), do: GPUI.Inspector.Recorder.start(runtime, opts)

  @doc """
  Stops a recording `record_start/2` started; returns `%{name:, steps:, path:}`, the
  flow's steps ready for `GPUI.Inspector.Flow.write!/2` and where it was written.
  """
  @spec record_stop(pid()) :: %{name: String.t(), steps: [map()], path: Path.t() | nil}
  def record_stop(recorder), do: GPUI.Inspector.Recorder.stop(recorder)

  ## Performance

  @doc """
  How fast the windows drew and how much memory the app holds, since mark `:since`
  (default `"default"`; without that mark, since each window opened): for each window
  (`:window` for one) the `frames` drawn, their average, 95th percentile and slowest
  build-and-paint time (`avg_ms`, `p95_ms`, `max_ms`) and how many took over `:slow_ms`
  (default 16.7 ms: a 60 Hz frame); `memory` with the BEAM's (`beam_mb`) and
  the process's resident memory (`rss_mb`) and, from a mark, their growth
  (`beam_growth_mb`, `rss_growth_mb`). `gc: true` collects garbage before reading memory.

  `mark: name` (or `true` for `"default"`) also takes that mark, after collecting
  garbage, so the next call measures from here; the memory it reports is the mark's, so
  after the collection too (`memory.after_gc: true` says so, as with `gc: true`). Mark
  after warming the app up, act, and measure (or `expect perf:`). See
  `GPUI.Inspector.Perf`.
  """
  @spec perf(GenServer.server(), keyword()) :: map()
  def perf(runtime, opts \\ []) do
    name = to_string(opts[:since] || "default")
    since = Perf.get_mark(runtime, name)
    measure = Keyword.take(opts, [:window, :slow_ms, :gc])

    case opts[:mark] do
      mark when mark in [nil, false] ->
        runtime
        |> Perf.measure(since, measure)
        |> Map.put(:since, since && name)

      mark ->
        mark = if mark == true, do: "default", else: to_string(mark)
        now = Perf.mark(runtime, mark)

        runtime
        |> Perf.measure(since, measure |> Keyword.delete(:gc) |> Keyword.put(:memory_at, now))
        |> Map.merge(%{since: since && name, mark: mark})
    end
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
  `gone: true` until none is; `:timeout` in ms (default 5000). Returns `%{query:, found:
  [element, ...]}`, or `%{query:, gone: true}`. A string query matches as a
  case-insensitive part of an id, label, name or text (`"Saved"` finds "changes saved as
  a new version"); when none of the matches is exactly it, `note` says so. Use a selector
  with `exact: true` (`[text: "Saved", exact: true]`) to wait for the whole text.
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
        |> with_note(substring_note(query, found))

      {:timeout, _found} ->
        raise ArgumentError,
              "timed out waiting for #{Locator.describe(query)} to #{if gone?, do: "disappear", else: "appear"}"
    end
  end

  defp with_note(result, nil), do: result
  defp with_note(result, note), do: Map.put(result, :note, note)

  # A string query found only as part of longer text ("Saved" in "changes saved as a new
  # version") is often not what was meant: say so, and how to ask for the whole text.
  defp substring_note(query, found) when is_binary(query) do
    needle = query |> String.replace_prefix("#", "") |> String.downcase()

    whole? =
      Enum.any?(found, fn element ->
        Enum.any?(
          [element.id, element.label, element.name, element[:text]],
          &(is_binary(&1) and String.downcase(&1) == needle)
        )
      end)

    unless whole? do
      "#{inspect(query)} matched #{length(found)} element(s) as a case-insensitive part of " <>
        "their id, label, name or text, none exactly (first: #{Model.describe(hd(found))}); " <>
        "for the whole text use the selector {\"text\": #{inspect(query)}, \"exact\": true}"
    end
  end

  defp substring_note(_selector, _found), do: nil

  @a11y_assertions ~w(tab_order a11y announced)a

  @doc """
  Asserts something about `target`, retrying until it holds or `:timeout` ms pass
  (default 5000). `assertion` is one of:

    * `text: pattern` - its text (a text run's, else the text inside it, else its label)
      contains `pattern` (case-insensitive), equals it with `exact: true`, or matches a
      `/regex/`. Prefer `exact: true`: `"Saved"` passes on "changes saved as a new
      version", and a pass on a part of the text carries a `note` saying so;
    * `value: value` - an input's or select's value, a pan/zoom viewport's zoom
      (`"150%"`);
    * `visible: boolean`, `hidden: true` (absent counts as hidden);
    * `enabled: boolean`, `disabled: true`;
    * `checked: boolean`, `focused: boolean`;
    * `selected: boolean`, `expanded: boolean` - its selected state (a tab, a list
      item, a grid row, an option) or expanded state (`accessibility_expanded`), as
      `find` and `aria_snapshot` report them; one that says nothing reads `false`;
    * `interaction: state` - the element's state `state` holds now (`"hover"`,
      `"active"`, `"focus-visible"`, `"group-hover/row"`...; see `interaction` in
      "Elements and their state"), or a list of states that all hold; `[]` for none;
    * `count: n` - how many elements `target` matches;
    * `assigns: path, equals: value` - the root assigns at `path` (a list of keys)
      equal `value` (`target` is ignored; pass nil), compared as JSON carries it: a
      `MapSet` equals a list of its elements in any order, a tuple the list of its
      elements, a `DateTime` (or `Date`, `Time`, `NaiveDateTime`) its ISO 8601 text;
    * `screenshot: name` - the window, or `target` when given, looks like the baseline
      image `name`, with `max_diff_pixels`, `max_diff_pixel_ratio`, `threshold`, `mask`,
      `animations`, `caret`, `update` and `dir` (see `GPUI.Inspector.Screenshot`);
    * `tab_order: [stop, ...]` - Tab visits exactly these stops in this order (each an
      element id or accessible name, case-insensitive, or a `/regex/`; see
      `tab_order/2`; `target` is ignored);
    * `a11y: %{max: n, rules:, exclude:, severity:, within:}` - `a11y_audit/2` finds at
      most `max` (default 0) problems, of `severity` `"error"` only when given;
    * `announced: pattern` - a live region announced text matching `pattern` (as
      `text:`), since the `since:` mark when given (see `announcements/2`).
    * `perf: %{max_frame_ms:, p95_frame_ms:, avg_frame_ms:, slow_frames:, min_frames:,
      memory_growth_mb:, beam_growth_mb:, since:, slow_ms:}` - what was drawn and how
      memory grew since mark `since` (see `perf/2`) stays within these limits, checked
      once (`GPUI.Inspector.Perf.expect/3`; `target` is ignored, `:window` checks one
      window).
    * `stub: %{name: name, called: fun, times: n}` - registered stub `name` received call
      `fun` `times` times (omit `times` for at least once), retrying until `:timeout` ms
      pass (`target` is ignored).

  Returns `%{pass: true, assertion:, observed: value}` (with a `note` when `text:` held on
  a part of the text only); raises with the last observed value when it never held.
  """
  @spec expect(GenServer.server(), target() | nil, keyword() | map(), keyword()) :: map()
  def expect(runtime, target, assertion, opts \\ []) do
    assertion = Map.new(assertion, fn {key, value} -> {to_atom_key(key), value} end)

    cond do
      Map.has_key?(assertion, :perf) ->
        Perf.expect(runtime, assertion.perf, opts)

      Map.has_key?(assertion, :stub) ->
        expect_stub(assertion.stub, opts)

      Map.has_key?(assertion, :screenshot) ->
        Screenshot.expect(runtime, target, assertion, opts)

      Enum.any?(@a11y_assertions, &Map.has_key?(assertion, &1)) ->
        expect_a11y(runtime, assertion, opts)

      true ->
        expect_state(runtime, target, assertion, opts)
    end
  end

  defp expect_stub(spec, opts) when is_map(spec) or is_list(spec) do
    options = Map.new(spec, fn {k, v} -> {to_string(k), v} end)
    name = options["name"] || raise ArgumentError, "expect stub requires name"
    called = options["called"] || raise ArgumentError, "expect stub requires called"
    times = options["times"]

    unless is_nil(times) or (is_integer(times) and times >= 0) do
      raise ArgumentError,
            "expect stub times must be a non-negative integer, got: #{inspect(times)}"
    end

    timeout = Keyword.get(opts, :timeout, @timeout)
    deadline = System.monotonic_time(:millisecond) + timeout
    called_str = to_string(called)
    poll_stub_expect(name, called_str, times, spec, timeout, deadline)
  end

  defp expect_stub(other, _opts),
    do:
      raise(ArgumentError, "expect stub takes a map with name and called, got: #{inspect(other)}")

  defp poll_stub_expect(name, called_str, times, expected, timeout, deadline) do
    all_calls = GPUI.Stub.calls(name)
    matching = Enum.filter(all_calls, &(Atom.to_string(&1.fun) == called_str))
    count = length(matching)
    holds? = if is_nil(times), do: count >= 1, else: count == times

    cond do
      holds? ->
        passed(:stub, expected, %{name: name, called: called_str, count: count, calls: matching})

      System.monotonic_time(:millisecond) >= deadline ->
        wanted = if is_nil(times), do: "at least 1 time", else: "#{times} time(s)"

        raise ArgumentError,
              "expect stub #{inspect(name)} called #{inspect(called_str)} #{wanted} failed " <>
                "after #{timeout}ms; observed #{count} call(s) " <>
                "(recorded: #{inspect(Enum.map(all_calls, & &1.fun))})"

      true ->
        Process.sleep(20)
        poll_stub_expect(name, called_str, times, expected, timeout, deadline)
    end
  end

  @typedoc "What a passing `expect/4` returns: the assertion that held and what was observed."
  @type passed :: %{pass: true, assertion: %{atom() => term()}, observed: term()}

  @doc false
  # The one shape of a passing expectation, whichever kind it is.
  @spec passed(atom(), term(), term()) :: passed()
  def passed(kind, expected, observed),
    do: %{pass: true, assertion: %{kind => expected}, observed: observed}

  defp expect_a11y(runtime, assertion, opts) do
    window_id = window_id(runtime, opts)
    exact = assertion[:exact] == true or opts[:exact] == true
    {kind, expected} = assertion |> Map.take(@a11y_assertions) |> Enum.at(0)
    {observe, holds?} = a11y_expectation(runtime, window_id, kind, expected, assertion, exact)

    case poll(runtime, window_id, opts, fn _model -> {:observed, observe.()} end, holds?) do
      {:ok, observed} ->
        passed(kind, expected, observed)

      {:timeout, observed} ->
        raise ArgumentError,
              "expect #{kind} #{inspect(expected)} failed after " <>
                "#{Keyword.get(opts, :timeout, @timeout)}ms; observed #{observed_list(observed)}"
    end
  end

  # Findings and announced texts one to a line; Tab stops as they are.
  defp observed_list([text | _] = texts) when is_binary(text),
    do: Enum.map_join(texts, &"\n  - #{&1}")

  defp observed_list(observed), do: inspect(observed)

  defp a11y_expectation(runtime, window_id, :tab_order, expected, _assertion, _exact)
       when is_list(expected) do
    observe = fn ->
      runtime
      |> tab_order(window: window_id, reverse: false)
      |> Map.fetch!(:stops)
      |> Enum.map(&Map.take(&1, [:id, :name]))
    end

    holds? = fn stops ->
      length(stops) == length(expected) and
        Enum.all?(Enum.zip(stops, expected), fn {stop, wanted} ->
          stop?(stop, to_string(wanted))
        end)
    end

    {observe, holds?}
  end

  defp a11y_expectation(runtime, window_id, :a11y, expected, _assertion, _exact)
       when is_map(expected) or is_list(expected) do
    options = Map.new(expected, fn {key, value} -> {to_string(key), value} end)
    max = options["max"] || 0
    severity = options["severity"] && to_string(options["severity"])

    audit_opts =
      [window: window_id, rules: options["rules"], exclude: options["exclude"]] ++
        if(options["within"], do: [within: options["within"]], else: []) ++
        if(options["pixels"] == false, do: [pixels: false], else: [])

    observe = fn ->
      for finding <- a11y_audit(runtime, audit_opts).findings,
          is_nil(severity) or finding.severity == severity,
          do: "#{finding.rule}: #{finding.message}"
    end

    {observe, &(length(&1) <= max)}
  end

  defp a11y_expectation(runtime, window_id, :announced, pattern, assertion, exact) do
    since = assertion[:since] || 0

    observe = fn ->
      runtime
      |> announcements(since: since, window: window_id)
      |> Map.fetch!(:announcements)
      |> Enum.map(& &1.text)
    end

    {observe, fn texts -> Enum.any?(texts, &Locator.text?(&1, pattern, exact)) end}
  end

  defp a11y_expectation(_runtime, _window_id, kind, expected, _assertion, _exact),
    do: raise(ArgumentError, "expect #{kind}: #{inspect(expected)} is no assertion")

  # A Tab stop is `wanted` by its id, or by its whole accessible name (or a /regex/).
  defp stop?(stop, wanted) do
    stop[:id] == wanted or
      (is_binary(stop[:name]) and
         (Locator.text?(stop.name, wanted, true) or
            String.downcase(stop.name) == String.downcase(wanted)))
  end

  defp expect_state(runtime, target, assertion, opts) do
    window_id = window_id(runtime, opts)
    exact = assertion[:exact] == true or opts[:exact] == true
    secret_step? = Keyword.get(opts, :masked, false) == true
    {kind, expected, observe, holds?} = expectation(runtime, target, assertion, exact)

    value_masking =
      if kind == :value and expected != nil do
        target_masking(runtime, "expect", %{
          "target" => target,
          "window" => window_id,
          "value" => expected
        })
      else
        :plain
      end

    if match?({:masked, _}, value_masking) do
      raise ArgumentError,
            "expect #{Locator.describe(target)} value failed: masked inputs do not expose their value"
    end

    case poll(runtime, window_id, opts, observe, holds?) do
      {:ok, observed} ->
        if kind == :value and secret_step? do
          passed(kind, "[masked]", "[masked]")
        else
          passed(kind, expected, observed)
          |> with_note(text_note(kind, expected, observed, exact))
        end

      {:timeout, observed} ->
        subject = if kind == :assigns, do: "assigns", else: Locator.describe(target)

        final_masking =
          if kind == :value and expected != nil and value_masking == :unknown do
            target_masking(runtime, "expect", %{
              "target" => target,
              "window" => window_id,
              "value" => expected
            })
          else
            value_masking
          end

        if match?({:masked, _}, final_masking) do
          raise ArgumentError,
                "expect #{subject} value failed: masked inputs do not expose their value"
        end

        hide_expected? =
          kind == :value and expected != nil and (secret_step? or final_masking != :plain)

        shown_expected = if hide_expected?, do: "[masked]", else: inspect(expected)

        shown_observed =
          if kind == :value and secret_step?, do: "[masked]", else: inspect(observed)

        raise ArgumentError,
              "expect #{subject} #{kind} #{shown_expected} failed after " <>
                "#{Keyword.get(opts, :timeout, @timeout)}ms; observed #{shown_observed}"
    end
  end

  # A text assertion that held on part of the text only (or ignoring case) says so, as
  # "Saved" passing on "changes saved as a new version" rarely means what it should.
  defp text_note(:text, pattern, observed, false)
       when is_binary(pattern) and is_binary(observed) do
    unless Locator.regex(pattern) || Locator.text?(observed, pattern, true) do
      "#{inspect(pattern)} passed as a case-insensitive part of #{inspect(observed)}; " <>
        "exact: true (--exact) asserts the whole text"
    end
  end

  defp text_note(_kind, _expected, _observed, _exact), do: nil

  @assertions ~w(text value visible hidden enabled disabled checked focused selected expanded
                 interaction count assigns tab_order a11y announced perf stub)a
  @screenshot_options ~w(screenshot max_diff_pixels max_diff_pixel_ratio threshold mask
                         animations caret update dir)a

  defp to_atom_key(key) when is_atom(key), do: key

  defp to_atom_key(key) when is_binary(key) do
    Enum.find(
      @assertions ++ @screenshot_options ++ [:equals, :exact, :since],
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
        {:assigns, expected, observe, &same?(&1, expected)}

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
    do: {state(target, :value), &same?(&1, value)}

  defp holds(:interaction, states, target, _exact) do
    wanted = states |> List.wrap() |> Enum.map(&to_string/1)

    holds? = fn held ->
      held = held || []
      if wanted == [], do: held == [], else: wanted -- held == []
    end

    {state(target, :interaction), holds?}
  end

  defp holds(key, value, target, _exact) when key in [:enabled, :checked, :focused],
    do: {state(target, key), &(&1 == value)}

  # Left out of the tree when false: not saying so reads as not selected or expanded.
  defp holds(key, value, target, _exact) when key in [:selected, :expanded] and is_boolean(value),
    do: {state(target, key), &(&1 == true == value)}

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

  # Whether `observed`, as Elixir holds it, equals `expected`, as JSON (or Elixir) writes
  # it: a MapSet equals a list of the same elements in any order, a tuple the list of its
  # elements, an atom its name, a map key its text (`inspect/1` of a key that is no
  # atom, string or number, as `GPUI.Inspector.Server.jsonable/1` writes it).
  defp same?(%MapSet{} = set, expected) when is_list(expected) or is_struct(expected, MapSet),
    do: same_set?(Enum.to_list(set), Enum.to_list(expected))

  defp same?(observed, %MapSet{} = set) when is_list(observed),
    do: same_set?(observed, Enum.to_list(set))

  defp same?(%MapSet{} = set, expected), do: comparable(set) == comparable(expected)

  defp same?(observed, expected) when is_tuple(observed),
    do: same?(Tuple.to_list(observed), expected)

  defp same?(observed, expected) when is_tuple(expected),
    do: same?(observed, Tuple.to_list(expected))

  defp same?(observed, expected) when is_list(observed) and is_list(expected),
    do:
      length(observed) == length(expected) and
        Enum.all?(Enum.zip_with(observed, expected, &same?/2))

  # A date or time equals its ISO 8601 text, as the endpoint writes it.
  defp same?(%type{} = observed, expected)
       when type in [DateTime, NaiveDateTime, Date, Time] and is_binary(expected),
       do: type.to_iso8601(observed) == expected

  defp same?(%_{} = observed, expected), do: same?(Map.from_struct(observed), expected)
  defp same?(observed, %_{} = expected), do: same?(observed, Map.from_struct(expected))

  defp same?(observed, expected) when is_map(observed) and is_map(expected) do
    observed = Map.new(observed, fn {key, item} -> {comparable_key(key), item} end)
    expected = Map.new(expected, fn {key, item} -> {comparable_key(key), item} end)

    map_size(observed) == map_size(expected) and
      Enum.all?(observed, fn {key, item} ->
        Map.has_key?(expected, key) and same?(item, expected[key])
      end)
  end

  defp same?(observed, expected), do: comparable(observed) == comparable(expected)

  # Each element of one list equals one of the other's, and the other way round.
  defp same_set?(observed, expected),
    do:
      all_found?(observed, expected, &same?/2) and all_found?(expected, observed, &same?(&2, &1))

  defp all_found?(items, others, same?),
    do: Enum.all?(items, fn item -> Enum.any?(others, &same?.(item, &1)) end)

  # Values as JSON carries them, so a wire assertion compares with what Elixir holds.
  defp comparable(value) when is_boolean(value) or is_nil(value), do: value
  defp comparable(value) when is_atom(value), do: Atom.to_string(value)
  defp comparable(value) when is_tuple(value), do: value |> Tuple.to_list() |> comparable()
  defp comparable(value) when is_list(value), do: Enum.map(value, &comparable/1)
  defp comparable(%MapSet{} = set), do: set |> Enum.map(&comparable/1) |> Enum.sort()
  defp comparable(%_{} = value), do: value |> Map.from_struct() |> comparable()

  defp comparable(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {comparable_key(key), comparable(item)} end)

  defp comparable(value) when is_float(value) and value == trunc(value), do: trunc(value)
  defp comparable(value), do: value

  defp comparable_key(key) when is_atom(key) or is_binary(key) or is_number(key),
    do: to_string(key)

  defp comparable_key(key), do: inspect(key)

  # Observes the window each frame until `done?` holds for what `observe` reports, or the
  # timeout passes: `{:ok, observed}` or `{:timeout, last observed}`.
  defp poll(runtime, window_id, opts, observe, done?) do
    budget = Drawn.budget(Keyword.get(opts, :timeout, @timeout))
    poll_loop(runtime, window_id, observe, done?, budget)
  end

  defp poll_loop(runtime, window_id, observe, done?, {deadline, _timeout} = budget) do
    # `{:observed, value}`, or `{:missing, why}` when there is nothing to observe yet.
    observed = observe.(model(runtime, window_id, budget))

    cond do
      match?({:observed, _}, observed) and done?.(elem(observed, 1)) ->
        {:ok, elem(observed, 1)}

      System.monotonic_time(:millisecond) >= deadline ->
        {:timeout, elem(observed, 1)}

      true ->
        settle_frame(runtime, window_id, 50, budget)
        poll_loop(runtime, window_id, observe, done?, budget)
    end
  end

  @doc "The last `limit` events the application handled (newest last)."
  @spec events(GenServer.server(), pos_integer()) :: [map()]
  def events(runtime, limit \\ 50) do
    runtime |> Runtime.events() |> Enum.take(-limit) |> Enum.map(&redact_event/1)
  end

  defp redact_event(event, force? \\ false)

  defp redact_event(%{value: _value} = event, true),
    do: event |> Map.delete(:masked) |> Map.put(:value, "[masked]")

  defp redact_event(%{masked: true, value: _value} = event, _force?),
    do: event |> Map.delete(:masked) |> Map.put(:value, "[masked]")

  defp redact_event(%{masked: true} = event, _force?), do: Map.delete(event, :masked)
  defp redact_event(event, _force?), do: event

  @non_text_keys ~w(tab enter return escape esc up down left right home end pageup pagedown
                    backspace delete)

  @doc false
  # Whether `keystroke` (with optional `modifiers`) produces text rather than being a
  # navigation, submit, F key or non-Alt Ctrl/Cmd shortcut.
  @spec text_producing_key?(term(), [String.t()]) :: boolean()
  def text_producing_key?(keystroke, modifiers \\ [])

  def text_producing_key?(keystroke, modifiers) when is_binary(keystroke) do
    full =
      if is_list(modifiers) and modifiers != [],
        do: Enum.map_join(modifiers, "-", &to_string/1) <> "-" <> keystroke,
        else: keystroke

    {mods, key} = split_keystroke(full)
    key = String.downcase(key)
    alt? = Enum.any?(mods, &(&1 in ~w(alt option)))

    shortcut? =
      Enum.any?(mods, &(&1 in ~w(ctrl control cmd command super win secondary platform primary)))

    key != "" and (alt? or (not shortcut? and key not in @non_text_keys and not f_key?(key)))
  end

  def text_producing_key?(_other, _modifiers), do: false

  defp split_keystroke(keystroke), do: do_split_keystroke(keystroke, [])

  defp do_split_keystroke(rest, mods) do
    lower = String.downcase(rest)

    case Enum.find(@modifiers, &String.starts_with?(lower, &1 <> "-")) do
      nil ->
        {Enum.reverse(mods), rest}

      mod ->
        suffix = binary_part(rest, byte_size(mod) + 1, byte_size(rest) - byte_size(mod) - 1)

        if suffix == "",
          do: {Enum.reverse(mods), rest},
          else: do_split_keystroke(suffix, [mod | mods])
    end
  end

  defp f_key?("f" <> rest), do: match?({n, ""} when n in 1..24, Integer.parse(rest))
  defp f_key?(_key), do: false

  @doc false
  # Classifies whether `cmd` with `args` targets a masked input. Fails closed: returns
  # `:plain` only when the target is positively resolved to a non-masked element (or no
  # element in the window has focus for focus-based commands), `{:masked, secret_key}`
  # when resolved to a masked element, and `:unknown` when the layout is unavailable, the
  # target is unresolved or ambiguous, or anything fails.
  @spec target_masking(GenServer.server(), String.t(), map(), keyword()) ::
          :plain | {:masked, String.t()} | :unknown
  def target_masking(runtime, cmd, args, opts \\ [])

  def target_masking(runtime, "expect", args, opts) do
    timeout = Keyword.get(opts, :timeout, @masking_read_ms)

    case {args["target"], Map.has_key?(args, "value")} do
      {nil, false} -> :plain
      {nil, true} -> :unknown
      {target, _has_value} -> element_masking(runtime, args["window"], target, timeout)
    end
  end

  def target_masking(runtime, cmd, args, opts) when cmd in ~w(fill compose) do
    timeout = Keyword.get(opts, :timeout, @masking_read_ms)

    case args["target"] do
      nil -> :unknown
      target -> element_masking(runtime, args["window"], target, timeout)
    end
  end

  def target_masking(runtime, "type", args, opts) do
    timeout = Keyword.get(opts, :timeout, @masking_read_ms)

    case args["into"] do
      nil -> focus_masking(runtime, args["window"], timeout)
      target -> element_masking(runtime, args["window"], target, timeout)
    end
  end

  def target_masking(runtime, "press", args, opts) do
    if text_producing_key?(args["key"], args["modifiers"] || []) do
      timeout = Keyword.get(opts, :timeout, @masking_read_ms)

      case args["target"] do
        nil -> focus_masking(runtime, args["window"], timeout)
        target -> element_masking(runtime, args["window"], target, timeout)
      end
    else
      :plain
    end
  end

  def target_masking(_runtime, _cmd, _args, _opts), do: :plain

  defp element_masking_value(%{masked: true} = element, target),
    do: {:masked, secret_key(element, target)}

  defp element_masking_value(_element, _target), do: :plain

  defp element_masking(runtime, window_opt, target, timeout) do
    with {:ok, model} <- safe_model(runtime, window_opt, timeout),
         {:ok, element} <- Locator.one(model, target) do
      element_masking_value(element, target)
    else
      _error -> :unknown
    end
  end

  defp focus_masking(runtime, window_opt, timeout) do
    case safe_model(runtime, window_opt, timeout) do
      {:ok, model} ->
        case focused_element(model) do
          %{masked: true} = element -> {:masked, secret_key(element, nil)}
          %{} -> :plain
          nil -> if model.focus, do: :unknown, else: :plain
        end

      :error ->
        :unknown
    end
  end

  defp safe_model(runtime, window_opt, timeout) do
    opts = if window_opt, do: [window: window_opt], else: []
    window_id = window_id(runtime, opts)

    case Drawn.read(runtime, window_id, Drawn.budget(timeout)) do
      {:ok, %{layout: %{} = layout, tree: tree}} -> {:ok, Model.build(layout, tree)}
      _other -> :error
    end
  rescue
    ArgumentError -> :error
  catch
    :exit, _reason -> :error
  end

  defp focused_element(model) do
    model.elements |> Enum.filter(&(&1.focused == true)) |> Enum.max_by(& &1.order, fn -> nil end)
  end

  defp secret_key(element, target) do
    cond do
      is_binary(element[:id]) and element.id != "" -> element.id
      is_binary(element[:name]) and element.name != "" -> element.name
      is_binary(target) and target != "" -> target
      true -> "secret"
    end
  end

  @doc "The window's root view assigns."
  @spec assigns(GenServer.server(), keyword()) :: map()
  def assigns(runtime, opts \\ []), do: window(runtime, opts).root.assigns

  @doc """
  Open dialogs in the window: `id`, `title` and the `buttons` in them (id, label or text),
  each pressable with `click/3`. File dialogs are `file_chooser/3`'s.
  """
  @spec dialogs(GenServer.server(), keyword()) :: [map()]
  def dialogs(runtime, opts \\ []) do
    window_id = window_id(runtime, opts)

    case Drawn.read(runtime, window_id, Drawn.budget(200)) do
      {:ok, %{layout: %{} = layout, tree: tree}} ->
        model = Model.build(layout, tree)
        Enum.map(model.dialogs, &dialog_from_model(model, &1))

      {:ok, %{layout: nil, tree: tree}} ->
        Enum.map(open_dialog_nodes(tree), &dialog_from_tree/1)

      {:error, _reason} ->
        window = window(runtime, opts)
        Enum.map(open_dialog_nodes(window.root.tree), &dialog_from_tree/1)
    end
  end

  defp dialog_from_model(model, dialog_index) do
    %{attrs: attrs} = Map.fetch!(model.nodes, dialog_index)

    buttons =
      model.nodes
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {_index, node} ->
        if dialog_index in node.ancestors and
             Map.has_key?(node.attrs, :"phx-click") and
             not inside_dialog_trigger?(node.ancestors, dialog_index, model.nodes) do
          [
            %{id: node.attrs[:id], label: node.attrs[:label], text: node.content}
            |> Map.reject(&(elem(&1, 1) in [nil, ""]))
          ]
        else
          []
        end
      end)

    %{id: attrs[:id], title: attrs[:title], buttons: buttons}
  end

  defp inside_dialog_trigger?(ancestors, dialog_index, nodes) do
    ancestors
    |> Enum.take_while(&(&1 != dialog_index))
    |> Enum.any?(&(nodes[&1].type == :ui_dialog_trigger))
  end

  defp dialog_from_tree(%{type: :ui_dialog, attrs: attrs} = dialog) do
    buttons =
      for %{attrs: button_attrs} = node <- descendants(dialog),
          Map.has_key?(button_attrs, :"phx-click"),
          do:
            %{id: button_attrs[:id], label: button_attrs[:label], text: text_of(node)}
            |> Map.reject(&(elem(&1, 1) in [nil, ""]))

    %{id: attrs[:id], title: attrs[:title], buttons: buttons}
  end

  defp open_dialog_nodes(%{type: :ui_dialog, attrs: %{open: false}}), do: []

  defp open_dialog_nodes(%{type: :ui_dialog, children: children} = dialog),
    do: [dialog | Enum.flat_map(children, &open_dialog_nodes/1)]

  defp open_dialog_nodes(%{children: children}),
    do: Enum.flat_map(children, &open_dialog_nodes/1)

  defp open_dialog_nodes(_leaf), do: []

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

      {:capture_unavailable, reason} ->
        raise ArgumentError, "screenshots are unavailable here: #{reason}"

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

  @doc false
  # For a trace's flow: what names the element `target` names now without its
  # generated-looking id (its role and name, text, ... as `GPUI.Inspector.Recorder` picks
  # with `stable: true`), keeping the target's `position`; nil when `target` names nothing
  # now or only the id names it. `same_set: true` (a `count` assertion) also needs the
  # replacement to match exactly the elements `target` matches, an `nth` not counting.
  @spec steady_target(GenServer.server(), target(), keyword()) :: String.t() | map() | nil
  def steady_target(runtime, target, opts \\ []) do
    model = model(runtime, window_id(runtime, opts))
    locator = Locator.parse(target)
    matches = Locator.all(model, locator)

    element =
      case Locator.one(model, locator) do
        {:ok, element} -> element
        _many_or_none -> List.first(matches)
      end

    with %{} <- element,
         steady when steady != nil <- Recorder.locator(model, element, stable: true),
         false <- steady == element.id,
         true <- !opts[:same_set] or same_matches?(model, steady, matches) do
      case target do
        %{"position" => position} -> steady |> steady_selector() |> Map.put("position", position)
        _other -> steady
      end
    else
      _none -> nil
    end
  rescue
    ArgumentError -> nil
  catch
    :exit, _gone -> nil
  end

  defp same_matches?(model, locator, matches) do
    indices = &(&1 |> Enum.map(fn element -> element.index end) |> Enum.sort())
    indices.(Locator.all(model, locator)) == indices.(matches)
  end

  defp steady_selector(id) when is_binary(id), do: %{"test_id" => id}
  defp steady_selector(selector), do: selector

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
    model = model(runtime, window_id, {deadline, state.timeout})

    case actionable(model, locator, checks, state.previous) do
      {:ok, element, point} ->
        {element, point, model}

      {:scroll, area, element} when state.scrolls < @scroll_attempts ->
        scroll_step(runtime, window_id, model, area, element)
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
      settle_frame(runtime, window_id, 16, {deadline, state.timeout})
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
    case resolve(model, locator, checks) do
      {:point, point} ->
        {:ok, nil, point}

      {:error, message} ->
        {:fail, :attached, message}

      # In an item a virtual list doesn't draw: the list scrolls to it.
      {:ok, %{reveal: %{collection: collection}} = element} ->
        {:scroll, Enum.find(model.elements, &(&1.index == collection)), element}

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

  # The element `locator` names. An action that waits for its target to be visible also
  # reaches what lazy collections don't draw (a virtual list's items far out of view,
  # `Model.offstage/1`): when nothing drawn matches, and for an `nth` match, which counts
  # every item, drawn or not, so it names the same item as the list scrolls.
  defp resolve(model, locator, checks) do
    drawn = Locator.one(model, locator)

    with true <- :visible in checks,
         true <- not match?({:ok, _}, drawn) or match?({:selector, %{nth: _}}, locator),
         [_ | _] = offstage <- Model.offstage(model),
         {:ok, _element} = found <-
           Locator.one(%{model | elements: model.elements ++ offstage}, locator) do
      found
    else
      _drawn_only -> drawn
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

  # Not drawn: its collection scrolls its item to the top of its view. The wheel would
  # take a turn per few items, a virtual list measuring the items it passes.
  defp scroll_step(runtime, window_id, model, area, %{reveal: _} = element) do
    reveal = %{
      kind: "reveal",
      x: 0,
      y: 0,
      key: area.id,
      clicks: Model.item_position(model, element)
    }

    case Runtime.inject_input(runtime, window_id, reveal) do
      :ok -> settle_frame(runtime, window_id, @settle_ms)
      {:error, reason} -> raise ArgumentError, "input reveal failed: #{inspect(reason)}"
    end
  end

  defp scroll_step(runtime, window_id, _model, area, element) do
    {dx, dy} = scroll_delta(area, element)
    center = {area.x + area.width / 2, area.y + area.height / 2}
    input!(runtime, window_id, :move, center)
    input!(runtime, window_id, :scroll, center, delta_x: -dx, delta_y: -dy)
    settle_frame(runtime, window_id, @settle_ms)
  end

  # How far `area` scrolls to show `element` whole, with a margin of 8 points.
  defp scroll_delta(area, element) do
    {past(element.x, element.width, area.x, area.width),
     past(element.y, element.height, area.y, area.height)}
  end

  defp past(start, _size, area_start, _area_size) when start < area_start,
    do: start - area_start - 8

  defp past(start, size, area_start, area_size) when start + size > area_start + area_size,
    do: start + size - (area_start + area_size) + 8

  defp past(_start, _size, _area_start, _area_size), do: 0

  defp within_area?({x, y}, area),
    do: x >= area.x and x < area.x + area.width and y >= area.y and y < area.y + area.height

  defp input!(runtime, window_id, kind, {x, y}, opts \\ []) do
    input =
      Map.merge(
        %{kind: Atom.to_string(kind), x: x, y: y},
        Map.new(opts, fn
          {:modifiers, mods} -> {:modifiers, validate_modifiers!(mods)}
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
  # handled events and the effect. `clipboard: true` also compares the clipboard's text.
  defp act(runtime, window_id, result, fun, opts \\ []) do
    collector = start_collector(runtime)
    clipboard? = Keyword.get(opts, :clipboard, false)
    masked? = Keyword.get(opts, :masked, false)
    secret_field = Keyword.get(opts, :secret_field)

    try do
      before = effect_probe(runtime, window_id, clipboard?)
      returned = fun.()
      settle_frame(runtime, window_id, @settle_ms)
      raw_events = stop_collector(collector)
      masked_event? = Enum.any?(raw_events, &(&1[:masked] == true))
      redact_action? = masked? or (secret_field != nil and masked_event?)
      events = Enum.map(raw_events, &redact_event(&1, redact_action?))
      result = if is_map(returned), do: Map.merge(result, returned), else: result

      result =
        if redact_action? do
          result
          |> redact_secret_field(secret_field)
          |> Map.put(:masked, true)
        else
          result
        end

      Map.merge(result, %{
        events: events,
        effect:
          effect(
            before,
            effect_probe(runtime, window_id, clipboard?),
            events,
            redact_action? or masked_event?
          )
      })
    after
      stop_collector(collector)
    end
  end

  defp redact_secret_field(result, nil), do: result

  defp redact_secret_field(result, field) do
    case Map.fetch(result, field) do
      {:ok, value} when is_binary(value) -> Map.put(result, field, "[masked]")
      _other -> result
    end
  end

  # The events an action made the application handle, gathered by a process of their own:
  # subscribing the caller would take runtime updates out of its mailbox (a test or view
  # that subscribed itself) and end its own subscription afterwards.
  defp start_collector(runtime) do
    caller = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.monitor(caller)
        :ok = Runtime.subscribe(runtime)
        send(caller, {ref, :subscribed})
        gather(GenServer.whereis(runtime), ref, [])
      end)

    receive do
      {^ref, :subscribed} ->
        Process.demonitor(monitor, [:flush])
        {pid, ref}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit({:inspector_collector, reason})
    end
  end

  defp gather(source, ref, batches) do
    receive do
      {:gpui, ^source, %GPUI.Runtime.Update{events: events}} ->
        gather(source, ref, [events | batches])

      {^ref, :stop, caller} ->
        # Updates already sent before the stop request are in the mailbox ahead of it.
        send(caller, {ref, :events, batches |> Enum.reverse() |> Enum.concat()})

      # The caller is gone without stopping it.
      {:DOWN, _monitor, :process, _caller, _reason} ->
        :ok
    end
  end

  # The collected events; later calls (the `after` clean-up) return [] once it stopped.
  defp stop_collector({pid, ref}) do
    if Process.alive?(pid) do
      monitor = Process.monitor(pid)
      send(pid, {ref, :stop, self()})

      receive do
        {^ref, :events, events} ->
          Process.demonitor(monitor, [:flush])
          events

        {:DOWN, ^monitor, :process, ^pid, _reason} ->
          []
      end
    else
      []
    end
  end

  defp effect_probe(runtime, window_id, clipboard?) do
    assigns = window(runtime, window: window_id).root.assigns

    frame =
      case Runtime.frame_token(runtime, window_id) do
        {:ok, generation} -> generation
        _unavailable -> nil
      end

    {assigns, frame, clipboard? && clipboard_text(runtime), GPUI.Stub.call_mark()}
  end

  # The clipboard's text as `{:text, text}`; nil on a display without clipboard control.
  defp clipboard_text(runtime) do
    case Runtime.environment(runtime, {:clipboard, :get}) do
      {:ok, %{text: text}} -> {:text, text}
      _unsupported -> nil
    end
  end

  defp effect(
         {assigns_before, frame_before, clipboard_before, stub_mark},
         {assigns_after, frame_after, clipboard_after, stub_mark_after},
         events,
         masked?
       ) do
    changed =
      for key <- Enum.uniq(Map.keys(assigns_before) ++ Map.keys(assigns_after)),
          Map.get(assigns_before, key) != Map.get(assigns_after, key),
          do: key

    redrawn = frame_before != nil and frame_after != frame_before
    copied = clipboard_before not in [nil, false] and clipboard_after != clipboard_before

    stub_calls =
      GPUI.Stub.calls_since(stub_mark, stub_mark_after)
      |> redact_stub_calls(masked?)

    %{
      handled: length(events),
      assigns_changed: Enum.sort(changed),
      redrawn: redrawn,
      stub_calls: stub_calls,
      verdict:
        cond do
          changed != [] -> "changed state"
          events != [] -> "handled, no state change"
          # A text field copies (or cuts a selection it then redraws) without an app event.
          copied -> "copied to the clipboard"
          # A control's own state (a menu opening, hover) redraws without telling the app.
          redrawn -> "no app event; the window redrew (a control's own change or hover)"
          true -> "no effect: nothing handled"
        end
    }
  end

  defp redact_stub_calls(calls, true),
    do: Enum.map(calls, &Map.put(&1, :args, "[masked]"))

  defp redact_stub_calls(calls, _plain), do: calls

  defp settle_frame(runtime, window_id, ms) do
    Process.sleep(ms)
    _ = Runtime.await_frame(runtime, window_id)
    :ok
  end

  # The same within a caller's `budget`: a window that stops drawing meanwhile shows in
  # the next read (`Drawn.read/3`).
  defp settle_frame(runtime, window_id, ms, budget) do
    Process.sleep(ms)
    _ = Runtime.await_frame(runtime, window_id, Drawn.frame_wait(budget))
    :ok
  end
end
