defmodule GPUI.Inspector.Recording do
  @moduledoc """
  Turns what a person did in a window into flow steps (`GPUI.Inspector.Flow`), the way a
  test recorder does: presses and releases become `click`, `dblclick` or `drag`, typing
  into an input becomes one `fill` with the text it ended up showing, typing elsewhere one
  `type`, other keys `press`, wheel turns over one area one `scroll` (with the modifiers
  held, as Ctrl/Cmd + wheel zooming), a trackpad pinch one `pinch`, choosing in a select
  `select_option`, files dragged in `drop_files`, and a system file dialog's answer a
  `file_chooser` step queued before the action that opened it.

  `GPUI.Inspector.Recorder` feeds it observations, each an input already resolved against
  the window the person saw (pure data, so the conversion is testable on its own):

    * `%{kind: :down | :up, point: {x, y}, button:, clicks:, modifiers:, target:,
      position:, element:}`: a press or release; `target` is a stable locator for the
      element under it (nil: none, the point is used), `position` the point from that
      element's top-left, `element` facts about it (`type`, `value`, `precise` when where
      it is pressed matters, as on a slider);
    * `%{kind: :key, key:, text:, modifiers:, focused:}`: a keystroke and the text it
      types; `focused` is `%{target:, editable:, value:}` for the element with keyboard
      focus (nil: none);
    * `%{kind: :scroll, target:, position:, dx:, dy:, modifiers:}`: a wheel turn in
      points, positive `dy` scrolling down; `position` is where on `target` it turned;
    * `%{kind: :pinch, target:, position:, phase:, delta:, modifiers:}`: a step of a
      trackpad pinch, `phase` `"start"`, `"move"` (magnifying by `1 + delta`), `"end"` or
      `"cancel"`;
    * `%{kind: :file_enter, paths:}`, `%{kind: :file_drop, target:}`, `%{kind: :file_exit}`;
    * `%{kind: :answer, value: paths | nil}`: a system file dialog was answered;
    * `%{kind: :value, target:, value:}`: what an element (the input being typed into, a
      select being chosen in) shows now.

  A press or keystroke may carry `field_value`: the text of the focused text field just
  before it was handled. When it ends what was being typed, that is the text typed: the
  `fill` takes it over any `:value` seen earlier, which may lag behind the keys.

  Every observation may carry `window` (nil for the first window). `modifiers` are
  `"ctrl"`, `"alt"`, `"shift"`, `"cmd"`; the platform's primary modifier (`"cmd"` on
  macOS, `"ctrl"` elsewhere, `new/1`'s `:primary`) is written `primary`, so the flow
  replays on any platform.
  """

  @drag_threshold 4
  @select_steps 12
  @editing_keys ~w(backspace delete left right home end up down)
  @editing_shortcuts ~w(a c x v z)
  @acting ~w(click dblclick fill type press drag scroll pinch select_option drop_files)

  @type observation :: map()
  @type step :: %{required(String.t()) => term()}

  # `steps` newest first.
  @opaque t :: %{
            steps: [step()],
            pending: nil | map(),
            files: nil | [String.t()],
            select: nil | map(),
            primary: String.t()
          }

  @doc "An empty recording. `:primary` is the platform's primary modifier (default this one's)."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    primary =
      Keyword.get_lazy(opts, :primary, fn ->
        if match?({:unix, :darwin}, :os.type()), do: "cmd", else: "ctrl"
      end)

    %{steps: [], pending: nil, files: nil, select: nil, primary: primary}
  end

  @doc """
  The elements whose current value the recording waits to learn (an input being typed
  into, a select being chosen in), as `{window, target}`: report each with a `:value`
  observation when it may have changed.
  """
  @spec watching(t()) :: [{pos_integer() | nil, term()}]
  def watching(state) do
    typing =
      case state.pending do
        %{kind: :typing, editable: true, target: target, window: window} -> [{window, target}]
        _other -> []
      end

    select = if s = state.select, do: [{s.window, s.target}], else: []
    Enum.uniq(typing ++ select)
  end

  @doc """
  Whether `observation` says what the input being typed into holds: it carries a
  `field_value` and arrived in that input's window.
  """
  @spec field_value?(t(), observation()) :: boolean()
  def field_value?(
        %{pending: %{kind: :typing, editable: true, window: window}},
        %{field_value: value} = observation
      )
      when is_binary(value),
      do: observation[:window] == window

  def field_value?(_state, _observation), do: false

  @doc "Whether keystrokes are being gathered into one typing step not written yet."
  @spec typing?(t()) :: boolean()
  def typing?(state), do: match?(%{kind: :typing}, state.pending)

  @doc "Adds an observation."
  @spec add(t(), observation()) :: t()
  def add(state, %{kind: :down} = down) do
    state |> take_field_value(down) |> flush() |> Map.put(:pending, %{kind: :press, down: down})
  end

  def add(%{pending: %{kind: :press, down: down}} = state, %{kind: :up} = up) do
    state = %{state | pending: nil}

    if distance(down.point, up.point) >= @drag_threshold,
      do: state |> unwatch_select() |> push(drag(down, up)),
      else: click(state, down, up)
  end

  # A release whose press began outside the window.
  def add(state, %{kind: :up}), do: state

  def add(state, %{kind: :key} = key), do: keystroke(state, key)

  def add(state, %{kind: :scroll, dx: dx, dy: dy} = scroll) do
    held = modifiers(scroll[:modifiers] || [], state.primary)
    same = {scroll.target, scroll[:window], held}
    zooming? = Enum.any?(held, &(&1 in ~w(primary ctrl cmd)))

    case state.pending do
      # A wheel turn with Ctrl or Cmd held zooms a pan/zoom viewport around the pointer,
      # by an amount the viewport bounds per turn: each is a step of its own, where it was.
      _pending when zooming? ->
        args =
          %{
            "target" => positioned(scroll),
            "dx" => round1(dx),
            "dy" => round1(dy),
            "modifiers" => held
          }
          |> with_window(scroll)

        state |> flush() |> unwatch_select() |> push(step("scroll", args))

      %{kind: :scroll, target: target, window: window, modifiers: modifiers} = pending
      when {target, window, modifiers} == same ->
        if reverses?(pending.dx, dx) or reverses?(pending.dy, dy),
          do: %{flush(state) | pending: %{pending | dx: dx, dy: dy}},
          else: %{state | pending: %{pending | dx: pending.dx + dx, dy: pending.dy + dy}}

      _other ->
        state = state |> flush() |> unwatch_select()

        %{
          state
          | pending: %{
              kind: :scroll,
              target: scroll.target,
              window: scroll[:window],
              modifiers: held,
              dx: dx,
              dy: dy
            }
        }
    end
  end

  def add(state, %{kind: :pinch, phase: "start"} = pinch) do
    state = state |> flush() |> unwatch_select()

    # Zooming is around the pointer: where on the viewport it began.
    pending = %{
      kind: :pinch,
      target: positioned(pinch),
      window: pinch[:window],
      modifiers: modifiers(pinch[:modifiers] || [], state.primary),
      runs: []
    }

    %{state | pending: pending}
  end

  # The steps' magnifications, multiplied while they go one way: a viewport stops at its
  # zoom limits during each step, so a pinch that turns back is replayed turning back.
  def add(%{pending: %{kind: :pinch} = pinch} = state, %{kind: :pinch, phase: "move"} = step) do
    factor = 1 + step.delta
    runs = if factor == 1, do: pinch.runs, else: add_pinch_run(pinch.runs, factor)

    %{state | pending: %{pinch | runs: runs}}
  end

  def add(%{pending: %{kind: :pinch}} = state, %{kind: :pinch, phase: "end"}), do: flush(state)

  def add(%{pending: %{kind: :pinch} = pinch} = state, %{kind: :pinch, phase: "cancel"}),
    do: flush(%{state | pending: Map.put(pinch, :cancel, true)})

  # Part of a pinch that began before the recording.
  def add(state, %{kind: :pinch}), do: state

  def add(state, %{kind: :file_enter, paths: paths}), do: %{flush(state) | files: paths}

  def add(%{files: [_ | _] = paths} = state, %{kind: :file_drop} = drop) do
    args = with_window(%{"target" => drop.target, "paths" => paths}, drop)
    %{unwatch_select(state) | files: nil} |> push(step("drop_files", args))
  end

  def add(state, %{kind: :file_drop}), do: state
  def add(state, %{kind: :file_exit}), do: %{state | files: nil}

  def add(state, %{kind: :answer, value: value} = answered) do
    state = flush(state)
    args = if is_list(value), do: %{"paths" => value}, else: %{"cancel" => true}
    answer = step("file_chooser", with_window(args, answered))
    window = answered[:window]

    # Before the action that opened the dialog: the latest one in its window so far.
    {after_action, before} =
      Enum.split_while(state.steps, &(&1["cmd"] not in @acting or &1["args"]["window"] != window))

    %{state | steps: after_action ++ insert_before_first(before, answer)}
  end

  def add(state, %{kind: :value, target: target, value: value} = seen) do
    state
    |> note_typed_value(target, seen[:window], value)
    |> note_selected(target, seen[:window], value)
  end

  @doc "The steps recorded, in order, with whatever was still being gathered written out."
  @spec steps(t()) :: [step()]
  def steps(state), do: state |> flush() |> Map.fetch!(:steps) |> Enum.reverse()

  @doc "A flow (`GPUI.Inspector.Flow.write!/2`'s shape) named `name`."
  @spec flow(t(), String.t()) :: map()
  def flow(state, name), do: %{"name" => name, "steps" => steps(state)}

  ## Pointer

  defp click(state, down, up) do
    args =
      %{"target" => click_target(down)}
      |> put_unless("button", down.button, "left")
      |> put_unless("modifiers", modifiers(down.modifiers, state.primary), [])
      |> with_window(down)

    case state.steps do
      [%{"cmd" => "click", "args" => ^args} | earlier] when up.clicks >= 2 ->
        %{state | steps: [step("dblclick", args) | earlier]}

      _first_click ->
        state = push(state, step("click", args))
        watch_select(state, down)
    end
  end

  defp add_pinch_run([run | earlier], factor) when run > 1 == factor > 1,
    do: [run * factor | earlier]

  defp add_pinch_run(runs, factor), do: [factor | runs]

  defp click_target(%{target: nil, point: {x, y}}), do: [round1(x), round1(y)]

  defp click_target(%{element: %{precise: true}, position: [_, _]} = press),
    do: positioned(press)

  defp click_target(%{target: target}), do: target

  defp drag(down, up) do
    with_window(%{"from" => positioned(down), "to" => positioned(up)}, down)
    |> then(&step("drag", &1))
  end

  # A target with where in it the press landed.
  defp positioned(%{target: nil, point: {x, y}}), do: [round1(x), round1(y)]

  defp positioned(%{target: target, position: [x, y]}) do
    position = [round1(x), round1(y)]

    case target do
      id when is_binary(id) -> %{"test_id" => id, "position" => position}
      %{} = selector -> Map.put(selector, "position", position)
      point -> point
    end
  end

  defp positioned(%{target: target}), do: target

  defp watch_select(state, %{element: %{type: type, value: value}} = down)
       when type in [:ui_select, :ui_combobox] do
    %{
      state
      | select: %{
          target: down.target,
          window: down[:window],
          value: value,
          before: length(state.steps) - 1,
          since: 0
        }
    }
  end

  defp watch_select(state, _down), do: state

  defp unwatch_select(state), do: %{state | select: nil}

  # The select shows another value: the steps since it was clicked chose it.
  defp note_selected(
         %{select: %{target: target, window: window} = select} = state,
         target,
         window,
         value
       )
       when value != select.value and not is_nil(value) do
    kept = Enum.drop(state.steps, length(state.steps) - select.before)
    option = step("select_option", with_window(%{"target" => target, "option" => value}, select))
    %{state | steps: [option | kept], select: nil}
  end

  defp note_selected(state, _target, _window, _value), do: state

  ## Keys

  defp keystroke(state, key) do
    focused = key[:focused]
    editable? = focused != nil and focused.editable == true
    typed = typed(key)

    cond do
      editable? and editing?(key, typed, state.primary) ->
        typing(state, key, focused, true, typed)

      typed != nil and not editable? ->
        typing(state, key, focused, false, typed)

      true ->
        state
        |> take_field_value(key)
        |> flush()
        |> push(step("press", with_window(%{"key" => keystroke_name(key, state.primary)}, key)))
    end
  end

  # The text the field being typed into had when an input ending the typing arrived in
  # its window.
  defp take_field_value(state, observation) do
    if field_value?(state, observation),
      do: put_in(state.pending.final, observation.field_value),
      else: state
  end

  # The text a keystroke types: printable, without a command modifier.
  defp typed(%{text: text, modifiers: modifiers}) when is_binary(text) and text != "" do
    if Enum.any?(modifiers, &(&1 in ~w(ctrl cmd fn))) or String.match?(text, ~r/\p{C}/u),
      do: nil,
      else: text
  end

  defp typed(_key), do: nil

  # Keys that edit an input's text: typing, deleting, moving the caret, and the primary
  # shortcuts for select all, copy, cut, paste and undo.
  defp editing?(_key, typed, _primary) when is_binary(typed), do: true

  defp editing?(%{key: key, modifiers: modifiers}, nil, primary) do
    (key in @editing_keys and Enum.all?(modifiers, &(&1 in ~w(shift alt)))) or
      (key in @editing_shortcuts and primary in modifiers and
         Enum.all?(modifiers, &(&1 in [primary, "shift"])))
  end

  defp typing(state, key, focused, editable, typed) do
    target = focused && focused.target
    window = key[:window]

    entry =
      if typed, do: {:text, typed}, else: {:key, key.key, keystroke_name(key, state.primary)}

    case state.pending do
      %{kind: :typing, target: ^target, window: ^window, editable: ^editable} = run ->
        %{state | pending: %{run | keys: [entry | run.keys]}}

      _other ->
        state = flush(state)
        state = if editable, do: unwatch_select(state), else: state

        run = %{
          kind: :typing,
          target: target,
          window: window,
          editable: editable,
          before: focused && focused.value,
          keys: [entry],
          final: nil
        }

        %{state | pending: run}
    end
  end

  defp note_typed_value(
         %{pending: %{kind: :typing, editable: true, target: target, window: window} = run} =
           state,
         target,
         window,
         value
       ),
       do: %{state | pending: %{run | final: value}}

  defp note_typed_value(state, _target, _window, _value), do: state

  defp keystroke_name(%{key: key, modifiers: modifiers}, primary) do
    Enum.join(modifiers(modifiers, primary) ++ [key], "-")
  end

  # In a fixed order, the primary modifier written `primary`.
  defp modifiers(modifiers, primary) do
    for name <- [primary | ~w(ctrl alt shift cmd)] |> Enum.uniq(), name in modifiers do
      if name == primary, do: "primary", else: name
    end
  end

  ## Writing steps out

  defp flush(%{pending: nil} = state), do: state
  defp flush(%{pending: %{kind: :press}} = state), do: state

  defp flush(%{pending: %{kind: :scroll} = scroll} = state) do
    args =
      %{"target" => scroll.target, "dx" => round1(scroll.dx), "dy" => round1(scroll.dy)}
      |> with_modifiers(scroll.modifiers)
      |> with_window(scroll)

    %{state | pending: nil} |> push(step("scroll", args))
  end

  defp flush(%{pending: %{kind: :pinch} = pinch} = state) do
    factor =
      case Enum.map(Enum.reverse(pinch.runs), &Float.round(&1 / 1, 3)) do
        [] -> 1.0
        [factor] -> factor
        factors -> factors
      end

    args =
      %{"target" => pinch.target, "factor" => factor}
      |> with_modifiers(pinch.modifiers)
      |> then(&if(pinch[:cancel], do: Map.put(&1, "cancel", true), else: &1))
      |> with_window(pinch)

    %{state | pending: nil} |> push(step("pinch", args))
  end

  defp flush(%{pending: %{kind: :typing} = run} = state) do
    state = %{state | pending: nil}
    keys = Enum.reverse(run.keys)
    typed = for {:text, text} <- keys, into: "", do: text

    cond do
      not run.editable and typed != "" ->
        push(state, step("type", with_window(%{"text" => typed}, run)))

      not run.editable ->
        state

      (value = run.final || simulated(run.before, keys)) != nil ->
        cond do
          value == run.before ->
            state

          # Typing a line break replays as Enter, which may submit the input: replay
          # what was pressed instead (earlier steps put the text before it in place).
          String.contains?(value, "\n") ->
            Enum.reduce(keystrokes(keys), state, &push(&2, with_window_step(&1, run)))

          true ->
            push(
              state,
              step("fill", with_window(%{"target" => run.target, "text" => value}, run))
            )
        end

      typed != "" ->
        push(state, step("type", with_window(%{"text" => typed}, run)))

      true ->
        state
    end
  end

  # What an input shows after `keys` typed at its end: known only for typing and
  # backspace. Graphemes are kept last first.
  defp simulated(before, keys) do
    keys
    |> Enum.reduce_while(Enum.reverse(String.graphemes(before || "")), fn
      {:text, text}, shown -> {:cont, Enum.reverse(String.graphemes(text), shown)}
      {:key, "backspace", _name}, [_last | shown] -> {:cont, shown}
      {:key, "backspace", _name}, [] -> {:cont, []}
      {:key, _other, _name}, _shown -> {:halt, nil}
    end)
    |> then(&(&1 && &1 |> Enum.reverse() |> Enum.join()))
  end

  # The keys of a typing run as steps: text typed in a row as one `type`, keys `press`.
  defp keystrokes(keys) do
    keys
    |> Enum.chunk_by(&match?({:text, _}, &1))
    |> Enum.flat_map(fn
      [{:text, _} | _] = texts -> [step("type", %{"text" => Enum.map_join(texts, &elem(&1, 1))})]
      presses -> for {:key, _key, name} <- presses, do: step("press", %{"key" => name})
    end)
  end

  defp with_window_step(%{"args" => args} = step, run),
    do: %{step | "args" => with_window(args, run)}

  defp reverses?(sum, delta), do: sum * delta < 0

  defp push(state, step) do
    select =
      case state.select do
        %{since: since} = select when since + 1 <= @select_steps -> %{select | since: since + 1}
        _expired -> nil
      end

    %{state | steps: [step | state.steps], select: select}
  end

  defp insert_before_first([], answer), do: [answer]
  defp insert_before_first([action | earlier], answer), do: [action, answer | earlier]

  defp step(cmd, args), do: %{"cmd" => cmd, "args" => args}

  defp with_window(args, %{window: window}) when is_integer(window),
    do: Map.put(args, "window", window)

  defp with_window(args, _observation), do: args

  defp with_modifiers(args, []), do: args
  defp with_modifiers(args, modifiers), do: Map.put(args, "modifiers", modifiers)

  defp put_unless(map, _key, value, value), do: map
  defp put_unless(map, _key, nil, _default), do: map
  defp put_unless(map, key, value, _default), do: Map.put(map, key, value)

  defp distance({x0, y0}, {x1, y1}), do: :math.sqrt((x1 - x0) ** 2 + (y1 - y0) ** 2)

  defp round1(number) when is_integer(number), do: number

  defp round1(number) do
    rounded = Float.round(number / 1, 1)
    if rounded == trunc(rounded), do: trunc(rounded), else: rounded
  end
end
