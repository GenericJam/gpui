defmodule GPUI.Inspector.Recording do
  @moduledoc """
  Turns what a person did in a window into flow steps (`GPUI.Inspector.Flow`), the way a
  test recorder does: presses and releases become `click`, `dblclick` or `drag`, typing
  into an input becomes one `fill` with the text it ended up showing, typing elsewhere one
  `type`, other keys `press` (a key held down one `press` with the `repeat` count of its
  auto-repeats; one with `release: false` and its continuation with `held: true` when
  other steps came during the hold, its modifiers or window changed or it outlasted one
  press), wheel turns over one area one `scroll`, choosing in a select `select_option`,
  files dragged in `drop_files`, and a system file dialog's answer a `file_chooser` step
  queued before the action that opened it.

  `GPUI.Inspector.Recorder` feeds it observations, each an input already resolved against
  the window the person saw (pure data, so the conversion is testable on its own):

    * `%{kind: :down | :up, point: {x, y}, button:, clicks:, modifiers:, target:,
      position:, element:}`: a press or release; `target` is a stable locator for the
      element under it (nil: none, the point is used), `position` the point from that
      element's top-left, `element` facts about it (`type`, `value`, `precise` when where
      it is pressed matters, as on a slider);
    * `%{kind: :key, key:, text:, modifiers:, focused:, held:}`: a keystroke and the text
      it types; `focused` is `%{target:, editable:, value:}` for the element with keyboard
      focus (nil: none); `held` (optional) is true for the auto-repeat of a key held down;
    * `%{kind: :scroll, target:, dx:, dy:}`: a wheel turn in points, positive `dy`
      scrolling down;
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
  @acting ~w(click dblclick fill type press drag scroll select_option drop_files)

  alias GPUI.Inspector

  @type observation :: map()
  @type step :: %{required(String.t()) => term()}

  # `steps` newest first. `held` is the key that went down last, and so is the one
  # auto-repeating: its name, the `press` args of its newest step and, typed where no
  # input has focus, its `text`.
  @opaque t :: %{
            steps: [step()],
            pending: nil | map(),
            files: nil | [String.t()],
            select: nil | map(),
            held: nil | %{key: String.t(), press: map(), text: nil | String.t()},
            primary: String.t()
          }

  @doc "An empty recording. `:primary` is the platform's primary modifier (default this one's)."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    primary =
      Keyword.get_lazy(opts, :primary, fn ->
        if match?({:unix, :darwin}, :os.type()), do: "cmd", else: "ctrl"
      end)

    %{steps: [], pending: nil, files: nil, select: nil, held: nil, primary: primary}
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
    same = {scroll.target, scroll[:window]}

    case state.pending do
      %{kind: :scroll, target: target, window: window} = pending when {target, window} == same ->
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
              dx: dx,
              dy: dy
            }
        }
    end
  end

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

  # The select shows another value: the steps since it was clicked chose it. A key held
  # through them goes on holding after it: its `held: true` presses stay, so the press
  # left down before the click is released. A key put down since is gone with them.
  defp note_selected(
         %{select: %{target: target, window: window} = select} = state,
         target,
         window,
         value
       )
       when value != select.value and not is_nil(value) do
    {chose, kept} = Enum.split(state.steps, length(state.steps) - select.before)
    option = step("select_option", with_window(%{"target" => target, "option" => value}, select))

    # Oldest first, the held presses before any key went down are the hold going on.
    going_on =
      chose
      |> Enum.reverse()
      |> Enum.take_while(&(not key_down?(&1)))
      |> Enum.filter(&match?(%{"cmd" => "press", "args" => %{"held" => true}}, &1))

    held =
      if Enum.any?(chose, &key_down?/1) and not typing?(state), do: nil, else: state.held

    %{state | steps: Enum.reverse(going_on, [option | kept]), select: nil, held: held}
  end

  defp note_selected(state, _target, _window, _value), do: state

  # A step a key going down wrote (rather than one held down going on).
  defp key_down?(%{"cmd" => "type"}), do: true
  defp key_down?(%{"cmd" => "press", "args" => args}), do: not Map.has_key?(args, "held")
  defp key_down?(_step), do: false

  ## Keys

  # The auto-repeat of a held key: one more `repeat` of the press that put it down, so the
  # replay holds the key as long and a command that runs once per press runs once. When
  # other steps came since (a click during the hold), the repeat comes with other
  # modifiers or in another window, or the press holds as long as one can, the press
  # leaves the key down (`release: false`) and a `held: true` press with the repeat's
  # keystroke and window goes on with the hold. Typed into an input, the repeats are text
  # the `fill` takes; without its press (held before the recording started) it is a press
  # of its own.
  defp keystroke(state, %{held: true} = key) do
    focused = key[:focused]
    press = with_window(%{"key" => keystroke_name(key, state.primary)}, key)

    editing? =
      focused != nil and focused.editable == true and editing?(key, typed(key), state.primary)

    with false <- editing?, {:ok, state} <- repeat_press(state, key, press) do
      state
    else
      _typed_or_unknown -> keystroke(state, %{key | held: false})
    end
  end

  defp keystroke(state, key) do
    focused = key[:focused]
    editable? = focused != nil and focused.editable == true
    typed = typed(key)
    press = with_window(%{"key" => keystroke_name(key, state.primary)}, key)

    cond do
      editable? and editing?(key, typed, state.primary) ->
        %{typing(state, key, focused, true, typed) | held: nil}

      typed != nil and not editable? ->
        %{typing(state, key, focused, false, typed) | held: held(key, press, typed)}

      true ->
        state
        |> take_field_value(key)
        |> flush()
        |> push(step("press", press))
        |> Map.put(:held, held(key, press, nil))
    end
  end

  # The key that went down last, the one the OS repeats: its name (whatever the
  # modifiers), the keystroke and window its last step has, and the text it typed.
  defp held(key, press, text), do: %{key: key.key, press: press, text: text}

  # The text the field being typed into had when an input ending the typing arrived in
  # its window.
  defp take_field_value(state, observation) do
    if field_value?(state, observation),
      do: put_in(state.pending.final, observation.field_value),
      else: state
  end

  # Typed where no input has focus: the last character typed went down with the key, a
  # press of its own now.
  defp repeat_press(
         %{
           pending: %{kind: :typing, editable: false, keys: [{:text, text} | typed]} = run,
           held: %{key: name, text: text} = held
         } = state,
         %{key: name} = key,
         press
       ) do
    state = flush(%{state | pending: %{run | keys: typed}})
    repeat_press(push(state, step("press", held.press)), key, press)
  end

  defp repeat_press(%{held: %{key: name} = held} = state, %{key: name}, press) do
    state = flush(state)

    # The newest step a key put down (only keys write `press` and `type` steps) is where
    # the held key went down, as no other key has since.
    with {later, [key_step | earlier]} <-
           Enum.split_while(state.steps, &(&1["cmd"] not in ~w(press type))),
         {:ok, args, older} <- put_down(key_step, held) do
      select = select_after_split(state.select, length(earlier), length(older))
      state = %{state | held: %{held | press: press}, select: select}
      earlier = older ++ earlier

      if later == [] and Map.drop(args, ~w(repeat held)) == press,
        do: {:ok, repeat(state, args, earlier)},
        else:
          {:ok, continue_hold(%{state | steps: later ++ [release_later(args) | earlier]}, press)}
    else
      _other -> :error
    end
  end

  defp repeat_press(_state, _key, _press), do: :error

  # A `type` step split at `at` (from the oldest step) into `steps` before the select
  # being watched was clicked: the click has as many more steps before it.
  defp select_after_split(%{before: before} = select, at, steps) when at < before,
    do: %{select | before: before + steps}

  defp select_after_split(select, _at, _steps), do: select

  # The press that put the held key down: a press step, or the last character of a
  # `type` (with the steps it leaves before it).
  defp put_down(%{"cmd" => "press", "args" => args}, %{press: press}) do
    if Map.drop(args, ~w(repeat held)) == press, do: {:ok, args, []}, else: :error
  end

  defp put_down(%{"cmd" => "type", "args" => args}, %{press: press, text: text})
       when is_binary(text) do
    typed = String.replace_suffix(args["text"], text, "")

    cond do
      args["window"] != press["window"] or typed == args["text"] -> :error
      typed == "" -> {:ok, press, []}
      true -> {:ok, press, [step("type", %{args | "text" => typed})]}
    end
  end

  defp put_down(_step, _held), do: :error

  # One more repeat, or as many as one press holds for: the key stays down for the next.
  defp repeat(state, args, earlier) do
    if Map.get(args, "repeat", 0) < Inspector.max_key_repeats(Map.has_key?(args, "held")),
      do: %{state | steps: [step("press", Map.update(args, "repeat", 1, &(&1 + 1))) | earlier]},
      else: continue_hold(%{state | steps: [release_later(args) | earlier]}, args)
  end

  defp release_later(args), do: step("press", Map.put(args, "release", false))

  defp continue_hold(state, args) do
    args = args |> Map.drop(~w(repeat held)) |> Map.merge(%{"held" => true, "repeat" => 1})
    push(state, step("press", args))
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
      |> with_window(scroll)

    %{state | pending: nil} |> push(step("scroll", args))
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
