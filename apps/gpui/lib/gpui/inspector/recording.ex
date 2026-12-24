defmodule GPUI.Inspector.Recording do
  @moduledoc """
  Turns what a person did in a window into flow steps (`GPUI.Inspector.Flow`), the way a
  test recorder does: presses and releases become `click`, `dblclick` or `drag`, typing
  into an input (an input method's compositions included) becomes one `fill` with the
  text it ended up showing, typing elsewhere one `type`, other keys `press` (see "Keys"
  below), wheel turns over one area one `scroll` (with the modifiers held, as Ctrl/Cmd +
  wheel zooming), a trackpad pinch one `pinch`, a press held still for half a second or
  more `long_press`, a finger on a touch screen `touch` (a tap, or with `by` a pan),
  choosing in a select `select_option`, files dragged in `drop_files`, and a system file
  dialog's answer a `file_chooser` step queued before the action that opened it.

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
    * `%{kind: :key_up, key:, modifiers:}`: a key came up;
    * `%{kind: :compose, key:, text:, focused:}`: an input method edited the focused
      input: `key` `"mark"` (`text` shown marked, being composed; empty cancels),
      `"commit"` (`text` in its place) or `"keep"` (the marked text kept);
    * `%{kind: :scroll, target:, position:, dx:, dy:, modifiers:}`: a wheel turn in
      points, positive `dy` scrolling down; `position` is where on `target` it turned;
    * `%{kind: :pinch, target:, position:, phase:, delta:, modifiers:}`: a step of a
      trackpad pinch, `phase` `"start"`, `"move"` (magnifying by `1 + delta`), `"end"` or
      `"cancel"`;
    * `%{kind: :touch, target:, position:, phase:}`: a finger on a touch screen, `phase`
      `"start"`, `"move"`, `"end"` or `"cancel"` (one finger at a time);
    * `%{kind: :file_enter, paths:}`, `%{kind: :file_drop, target:}`, `%{kind: :file_exit}`;
    * `%{kind: :answer, value: paths | nil}`: a system file dialog was answered;
    * `%{kind: :value, target:, value:}`: what an element (the input being typed into, a
      select being chosen in) shows now.

  Presses, releases and touches may carry `time_ms`, when they arrived (wall-clock
  milliseconds since the UNIX epoch): a left press released unmodified where it began at
  least 500 ms later is a `long_press` held that long, and a touch held as long without
  moving a `touch` with that `hold`.

  A press or keystroke may carry `field_value`: the text of the focused text field just
  before it was handled. When it ends what was being typed, that is the text typed: the
  `fill` takes it over any `:value` seen earlier, which may lag behind the keys.

  Every observation may carry `window` (nil for the first window). `modifiers` are
  `"ctrl"`, `"alt"`, `"shift"`, `"cmd"`; the platform's primary modifier (`"cmd"` on
  macOS, `"ctrl"` elsewhere, `new/1`'s `:primary`) is written `primary`, so the flow
  replays on any platform.

  ## Keys

  Keys are written as the keyboard sent them, so a replay sends the same key downs,
  auto-repeats and releases: a command that runs once per press (`GPUI.Command`'s
  `repeat: false`) runs as often as it did. A key pressed and released with nothing
  recorded in between is one `press`, with the `repeat` count of the auto-repeats that
  came right after it. Otherwise the steps say what happened while it was down: its
  `press` leaves it down (`release: false`); each run of its auto-repeats with one
  keystroke and window (modifiers pressed or released, another window focused) is a
  `press` with `held: true` and their `repeat` count, `release: false` while it stays
  down; its release is a `held: true` press of the keystroke it came up as, or ends the
  last run of repeats. A run holds the key for at most one press's 60 s. Keys typed into
  an input are the `fill`'s text and keys typing elsewhere the `type`'s (until one is
  held down); the auto-repeats of one held into or out of an input are text there and
  held presses elsewhere. An input method's compositions in an input are typing there
  too, and so are dead keys (`dead_acute`, ...); in another element taking text (a text
  surface) each composition edit is a `compose` step. The steps that chose in a select
  become its `select_option`, less any release among them of a key that went down
  before: that release follows it.

  A key's name can change while it is down. Platforms name a shifted symbol or digit by
  what it types and drop the Shift (X11, macOS and Windows alike): Ctrl+Shift+= goes down
  as `ctrl-+` and, Shift released first, comes up as `ctrl-=`; Shift+1 goes down as `!`
  and repeats or comes up as `1`. The input observed says which key, not which physical
  key, so a repeat or release named after no key down is of the newest one-character
  key down in its window, if any: a renamed key is one character (letters keep their
  name), and the OS repeats the key pressed last. It goes on with that key's hold, and
  the release, under the name it came up as, is a step of its own. A named key (`left`,
  `space`) never takes such a release: one coming up that went down before the
  recording started ends nothing.
  """

  @drag_threshold 4
  # How long a press is held before it is a long press (GPUI's touch long press time).
  @long_press_ms 500
  @select_steps 12
  @editing_keys ~w(backspace delete left right home end up down)
  @editing_shortcuts ~w(a c x v z)
  @masked_passthrough_keys ~w(tab enter escape pageup pagedown)
  @acting ~w(click dblclick fill type press drag scroll pinch long_press touch select_option
             drop_files)

  alias GPUI.Inspector

  @type observation :: map()
  @type step :: %{required(String.t()) => term()}

  # `steps` newest first. `open` is the key whose step is the newest, written as pressed
  # and released until something else comes before its release. `down` is the keys down,
  # newest first: their name, what their release writes (`:open`: it ends the newest
  # step; `:explicit`: a step of its own, as their key step left them down; `:absorbed`:
  # nothing, they were typed or chosen in a select) and the window they went down or
  # last repeated in.
  @opaque t :: %{
            steps: [step()],
            pending: nil | map(),
            files: nil | [String.t()],
            select: nil | map(),
            open: nil | %{key: String.t()},
            down: [{String.t(), :open | :explicit | :absorbed, pos_integer() | nil}],
            primary: String.t()
          }

  @doc "An empty recording. `:primary` is the platform's primary modifier (default this one's)."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    primary =
      Keyword.get_lazy(opts, :primary, fn ->
        if match?({:unix, :darwin}, :os.type()), do: "cmd", else: "ctrl"
      end)

    %{
      steps: [],
      pending: nil,
      files: nil,
      select: nil,
      open: nil,
      down: [],
      primary: primary
    }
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
        %{kind: :typing, editable: true, masked: true} -> []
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

  @doc """
  Whether a key's release (`%{kind: :key_up}`) is written as a step, ending what is
  being typed.
  """
  @spec releases?(t(), observation()) :: boolean()
  def releases?(state, %{kind: :key_up} = up),
    do: match?({_name, how, _keystroke} when how in [:open, :explicit], down_key(state, up))

  @doc "Adds an observation."
  @spec add(t(), observation()) :: t()
  def add(state, %{kind: :down} = down) do
    state |> take_field_value(down) |> flush() |> Map.put(:pending, %{kind: :press, down: down})
  end

  def add(%{pending: %{kind: :press, down: down}} = state, %{kind: :up} = up) do
    state = %{state | pending: nil}

    cond do
      distance(down.point, up.point) >= @drag_threshold ->
        state |> unwatch_select() |> push(drag(down, up))

      held = long_press(down, up) ->
        args = with_window(%{"target" => click_target(down), "duration" => held}, down)
        push(state, step("long_press", args))

      true ->
        click(state, down, up)
    end
  end

  # A release whose press began outside the window.
  def add(state, %{kind: :up}), do: state

  def add(state, %{kind: :touch, phase: "start"} = touch),
    do: state |> flush() |> Map.put(:pending, %{kind: :touch, start: touch})

  def add(%{pending: %{kind: :touch, start: start}} = state, %{kind: :touch, phase: "end"} = lift) do
    {x, y} = start.point
    {to_x, to_y} = lift.point

    args =
      if distance(start.point, lift.point) >= @drag_threshold,
        do: %{"target" => positioned(start), "by" => [round1(to_x - x), round1(to_y - y)]},
        else: %{"target" => click_target(start)}

    args =
      case held(start, lift) do
        held when is_integer(held) and held >= @long_press_ms and not is_map_key(args, "by") ->
          Map.put(args, "hold", held)

        _quick ->
          args
      end

    %{state | pending: nil} |> push(step("touch", with_window(args, start)))
  end

  # A cancelled touch did nothing; moves only lead to where it lifts.
  def add(%{pending: %{kind: :touch}} = state, %{kind: :touch, phase: "cancel"}),
    do: %{state | pending: nil}

  # Moves, and the rest of a touch that began before the recording.
  def add(state, %{kind: :touch}), do: state

  def add(state, %{kind: :key} = key), do: keystroke(state, key)
  def add(state, %{kind: :key_up} = up), do: release(state, up)

  # Text an input method composes in an input is typed there: the `fill` writes what the
  # input ended up showing (or a secret placeholder for a masked input).
  def add(state, %{kind: :compose, focused: %{editable: true} = focused} = composed) do
    if composed[:masked] == true or focused[:masked] == true do
      gather_masked(state, composed[:window], focused)
    else
      gather(
        state,
        composed[:window],
        focused,
        true,
        {:compose, composed.key, composed.text},
        nil
      )
    end
  end

  # In another element taking text (a text surface, whose text no `fill` replays), each
  # edit is a `compose` step, after what was typed there before it.
  def add(state, %{kind: :compose, focused: %{target: target}} = composed)
      when not is_nil(target) do
    step = keystroke_step({:compose, composed.key, composed.text}, target)
    state |> flush() |> push(with_window_step(step, composed))
  end

  def add(state, %{kind: :compose}), do: state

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

  def add(state, %{kind: :stub, args: args}) when is_map(args) do
    state |> flush() |> unwatch_select() |> push(step("stub", args))
  end

  def add(state, %{kind: :answer, value: value} = answered) do
    state = flush(state)
    args = if is_list(value), do: %{"paths" => value}, else: %{"cancel" => true}
    answer = step("file_chooser", with_window(args, answered))
    window = answered[:window]

    # Before the action that opened the dialog: the latest one in its window so far (a
    # key's repeats or release open none).
    {after_action, before} = Enum.split_while(state.steps, &(not opens?(&1, window)))

    %{state | steps: after_action ++ insert_before_first(before, answer)}
  end

  def add(state, %{kind: :value, target: target, value: value} = seen) do
    state
    |> note_typed_value(target, seen[:window], value)
    |> note_selected(target, seen[:window], value)
  end

  defp opens?(%{"cmd" => "press", "args" => %{"held" => true}}, _window), do: false
  defp opens?(step, window), do: step["cmd"] in @acting and step["args"]["window"] == window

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

  # How long a left press released unmodified, once, was held when that makes it a long
  # press; nil otherwise.
  defp long_press(%{button: "left", modifiers: []} = down, %{clicks: clicks} = up)
       when clicks <= 1 do
    case held(down, up) do
      held when is_integer(held) and held >= @long_press_ms -> held
      _quick -> nil
    end
  end

  defp long_press(_down, _up), do: nil

  defp held(%{time_ms: from}, %{time_ms: to}) when is_integer(from) and is_integer(to),
    do: to - from

  defp held(_start, _end), do: nil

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

  # The select shows another value: the steps since it was clicked chose it. Keys held
  # through them still come up: a release among them (of a key that went down before the
  # click) follows the select_option; their repeats only moved the highlight. A key
  # left down among them is gone with them, and so is its release when it comes.
  defp note_selected(
         %{select: %{target: target, window: window} = select} = state,
         target,
         window,
         value
       )
       when value != select.value and not is_nil(value) do
    {chose, kept} = Enum.split(state.steps, length(state.steps) - select.before)
    option = step("select_option", with_window(%{"target" => target, "option" => value}, select))
    # The key step written last (the newest of them) is still down.
    chose =
      case {state.open, chose} do
        {%{}, [%{"args" => args} = newest | earlier]} ->
          [%{newest | "args" => Map.put(args, "release", false)} | earlier]

        _released ->
          chose
      end

    {releases, down, _put_down} =
      chose
      |> Enum.reverse()
      |> Enum.reduce({[], state.down, MapSet.new()}, &chosen_key/2)

    %{state | steps: releases ++ [option | kept], select: nil, open: nil, down: down}
  end

  defp note_selected(state, _target, _window, _value), do: state

  # A step that chose in a select, oldest first, for the releases written after it: a
  # release of a key put down before them. Keys put down among them are forgotten.
  defp chosen_key(%{"cmd" => "press", "args" => %{"held" => true} = args}, acc) do
    {releases, down, put} = acc

    if args["release"] == false or MapSet.member?(put, bare_key(args["key"])),
      do: acc,
      else: {[step("press", Map.delete(args, "repeat")) | releases], down, put}
  end

  defp chosen_key(%{"cmd" => "press", "args" => args}, {releases, down, put}) do
    key = bare_key(args["key"])
    down = if args["release"] == false, do: down_mark(down, key, :absorbed), else: down
    {releases, down, MapSet.put(put, key)}
  end

  defp chosen_key(_step, acc), do: acc

  ## Keys

  # The keyboard as it was used: a key pressed and released with nothing else between is a
  # `press`, and its auto-repeats right after it its `repeat` count. Otherwise the press
  # leaves the key down (`release: false`), each run of repeats with one keystroke and
  # window (the modifiers or window may change while the key is down) is a `held: true`
  # press, and the release is a `held: true` press without repeats (or ends the last run
  # of repeats). A repeat stays a repeat on replay, so a shortcut that runs once per press
  # runs as often as it did. Keys typed into an input are the `fill`'s text, keys typing
  # text elsewhere a `type`'s, unless they are held down.
  defp keystroke(state, key) do
    focused = key[:focused]
    editable? = focused != nil and focused.editable == true
    masked? = key[:masked] == true or (focused != nil and focused[:masked] == true)
    typed = if masked?, do: nil, else: typed(key)

    cond do
      masked? and not masked_passthrough?(key, state.primary) ->
        if editable? do
          state = gather_masked(state, key[:window], focused)
          if key.key == "", do: state, else: absorb(state, key)
        else
          state
        end

      editable? and editing?(key, typed, state.primary) ->
        state |> typing(key, focused, true, typed) |> absorb(key)

      key[:held] == true ->
        repeat(state, key)

      typed != nil and not editable? ->
        state |> typing(key, focused, false, typed) |> absorb(key)

      true ->
        state
        |> take_field_value(key)
        |> flush()
        |> put_down(key.key, press_args(state, key))
    end
  end

  # The text the field being typed into had when an input ending the typing arrived in
  # its window.
  defp take_field_value(state, observation) do
    if field_value?(state, observation),
      do: put_in(state.pending.final, observation.field_value),
      else: state
  end

  # Its release needs no step of its own: it is typed. A key held down through typing is
  # still the key whose release is written.
  defp absorb(state, %{key: name} = key) do
    if key[:held] == true and match?({_name, :explicit, _}, List.keyfind(state.down, name, 0)),
      do: state,
      else: %{state | down: down_put(state.down, name, :absorbed, key[:window])}
  end

  # A key goes down: the newest step, released by its release if nothing comes between.
  defp put_down(state, name, args) do
    state = push(state, step("press", args))
    %{state | open: %{key: name}, down: down_put(state.down, name, :open, args["window"])}
  end

  defp repeat(state, key) do
    args = press_args(state, key)

    case state do
      # The last key typed where no input has focus is the one repeating: a press of its own.
      %{pending: %{kind: :typing, editable: false, last: %{} = last} = run} ->
        state = flush(%{state | pending: %{run | keys: tl(run.keys), last: nil}})
        state |> put_down(last.key, last.press) |> repeat(key)

      # Right after the key step written last (a mouse button may be down).
      %{open: %{}, pending: pending, steps: [%{"cmd" => "press", "args" => newest} | earlier]} ->
        if (is_nil(pending) or match?(%{kind: :press}, pending)) and one_more?(newest, args),
          do: %{
            state
            | steps: [step("press", Map.update(newest, "repeat", 1, &(&1 + 1))) | earlier]
          },
          else: state |> flush() |> held_repeats(key, args)

      _other ->
        state |> flush() |> held_repeats(key, args)
    end
  end

  # The newest step takes one more repeat: the same keystroke in the same window, and it
  # holds the key for less than one press can.
  defp one_more?(newest, args) do
    Map.drop(newest, ~w(held repeat)) == args and
      Map.get(newest, "repeat", 0) < Inspector.max_key_repeats(Map.has_key?(newest, "held"))
  end

  # A run of repeats of the key down by that name, or renamed (see the moduledoc), or
  # held since before the recording started: the newest step, which its release ends.
  defp held_repeats(state, key, args) do
    state = push(state, step("press", Map.merge(args, %{"held" => true, "repeat" => 1})))

    down =
      case down_key(state, key) do
        {name, _how, _window} -> List.keydelete(state.down, name, 0)
        nil -> state.down
      end

    %{state | open: %{key: key.key}, down: [{key.key, :open, key[:window]} | down]}
  end

  # A key comes up: the end of the key step written last, or a release of its own when
  # its key was left down (`release: false`) or came up under another name; a typed
  # key's needs none.
  # A redacted key release from a masked input carries no key name to emit.
  defp release(state, %{key: ""}), do: state

  defp release(state, up) do
    {name, renamed?} =
      case down_key(state, up) do
        {name, _how, _window} -> {name, name != up.key}
        nil -> {up.key, false}
      end

    state =
      case {state.pending, state.open} do
        {%{kind: :typing, last: %{key: ^name}} = run, _open} ->
          %{state | pending: %{run | last: nil}}

        # Typing or scrolling came after the key went down: written before its release.
        {%{kind: kind}, %{key: ^name}} when kind in [:typing, :scroll] ->
          flush(state)

        _other ->
          state
      end

    # Replayed under the name it went down as and the one it came up as.
    state =
      if renamed? and match?(%{key: ^name}, state.open), do: leave_down(state), else: state

    case {state.open, List.keyfind(state.down, name, 0)} do
      {%{key: ^name}, _down} ->
        %{state | open: nil, down: List.keydelete(state.down, name, 0)}

      {_open, {^name, :explicit, _window}} ->
        args = with_window(%{"key" => keystroke_name(up, state.primary), "held" => true}, up)
        state = state |> flush() |> push(step("press", args))
        %{state | down: List.keydelete(state.down, name, 0)}

      {_open, _absorbed_or_unknown} ->
        %{state | down: List.keydelete(state.down, name, 0)}
    end
  end

  # The key down an auto-repeat or release is of: by its name, else the newest
  # one-character key down in its window (renamed with Shift; see the moduledoc).
  defp down_key(state, %{key: name} = key) do
    cond do
      down = List.keyfind(state.down, name, 0) ->
        down

      one_character?(name) ->
        Enum.find(state.down, fn {down, _how, window} ->
          window == key[:window] and one_character?(down)
        end)

      true ->
        nil
    end
  end

  defp one_character?(name), do: match?({_grapheme, ""}, String.next_grapheme(name))

  # Newest first: `name` goes down, or repeats.
  defp down_put(down, name, how, window),
    do: [{name, how, window} | List.keydelete(down, name, 0)]

  defp down_mark(down, name, how) do
    case List.keyfind(down, name, 0) do
      {^name, _how, window} -> List.keyreplace(down, name, 0, {name, how, window})
      nil -> down
    end
  end

  defp press_args(state, key),
    do: with_window(%{"key" => keystroke_name(key, state.primary)}, key)

  # A keystroke's key without its modifiers.
  defp bare_key(keystroke),
    do: String.replace(keystroke, ~r/^((primary|ctrl|alt|shift|cmd)-)+/, "")

  # The text a keystroke types: printable, without a command modifier.
  defp typed(%{text: text, modifiers: modifiers}) when is_binary(text) and text != "" do
    if Enum.any?(modifiers, &(&1 in ~w(ctrl cmd fn))) or String.match?(text, ~r/\p{C}/u),
      do: nil,
      else: text
  end

  defp typed(_key), do: nil

  # Keys that edit an input's text: typing, dead keys, deleting, moving the caret, and the
  # primary shortcuts for select all, copy, cut, paste and undo.
  defp editing?(_key, typed, _primary) when is_binary(typed), do: true

  defp editing?(%{key: "dead_" <> _accent, modifiers: modifiers}, nil, _primary),
    do: Enum.all?(modifiers, &(&1 in ~w(shift alt)))

  defp editing?(%{key: key, modifiers: modifiers}, nil, primary) do
    (key in @editing_keys and Enum.all?(modifiers, &(&1 in ~w(shift alt)))) or
      (key in @editing_shortcuts and primary in modifiers and
         Enum.all?(modifiers, &(&1 in [primary, "shift"])))
  end

  # Inside a masked field, only submit/paging/F keys (without Alt) and non-editing
  # Cmd/Ctrl shortcuts without Alt may be recorded as key presses. Everything else
  # (plain chars, Shift/Option/AltGr combos, dead keys, editing keys) is absorbed.
  defp masked_passthrough?(%{key: key, modifiers: modifiers} = pressed, primary)
       when is_binary(key) and is_list(modifiers) do
    recordable? =
      "ctrl" in modifiers or "cmd" in modifiers or key in @masked_passthrough_keys or
        f_key?(key)

    recordable? and "alt" not in modifiers and key != "" and key not in @editing_keys and
      not editing?(pressed, nil, primary)
  end

  defp masked_passthrough?(_key, _primary), do: false

  defp f_key?("f" <> number), do: match?({n, ""} when n in 1..24, Integer.parse(number))

  defp f_key?(_key), do: false

  # `last` is the key that typed the newest text where no input has focus, while it is
  # down: when it repeats, it is a press of its own.
  defp typing(state, key, focused, editable, typed) do
    entry =
      if typed, do: {:text, typed}, else: {:key, key.key, keystroke_name(key, state.primary)}

    last =
      if typed != nil and not editable, do: %{key: key.key, press: press_args(state, key)}

    gather(state, key[:window], focused, editable, entry, last)
  end

  # `entry` joins what is being typed into the focused element in `window`, else starts it.
  defp gather(state, window, focused, editable, entry, last) do
    target = focused && focused.target

    case state.pending do
      %{kind: :typing, target: ^target, window: ^window, editable: ^editable} = run ->
        %{state | pending: %{run | keys: [entry | run.keys], last: last}}

      _other ->
        state = flush(state)
        state = if editable, do: unwatch_select(state), else: state

        run = %{
          kind: :typing,
          target: target,
          window: window,
          editable: editable,
          masked: false,
          before: focused && focused.value,
          keys: [entry],
          last: last,
          final: nil
        }

        %{state | pending: run}
    end
  end

  defp gather_masked(state, window, focused) do
    target = focused && focused.target
    secret = secret_key(focused, target)

    case state.pending do
      %{kind: :typing, target: ^target, window: ^window, editable: true, masked: true} ->
        state

      _other ->
        state = state |> flush() |> unwatch_select()

        run = %{
          kind: :typing,
          target: target,
          secret: secret,
          window: window,
          editable: true,
          masked: true,
          before: nil,
          keys: [],
          last: nil,
          final: nil
        }

        %{state | pending: run}
    end
  end

  defp secret_key(focused, target) do
    cond do
      is_binary(focused[:secret]) and focused[:secret] != "" -> focused[:secret]
      is_binary(target) and target != "" -> target
      is_map(target) and is_binary(target["name"]) and target["name"] != "" -> target["name"]
      true -> "secret"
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
  # A touch still down when something else came is no step.
  defp flush(%{pending: %{kind: :touch}} = state), do: %{state | pending: nil}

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

  defp flush(%{pending: %{kind: :typing, masked: true} = run} = state) do
    state = %{state | pending: nil}
    args = with_window(%{"target" => run.target, "secret" => run.secret}, run)
    push(state, step("fill", args))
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
            Enum.reduce(keystrokes(keys, run.target), state, &push(&2, with_window_step(&1, run)))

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
  # backspace (not for other keys or compositions). Graphemes are kept last first.
  defp simulated(before, keys) do
    keys
    |> Enum.reduce_while(Enum.reverse(String.graphemes(before || "")), fn
      {:text, text}, shown -> {:cont, Enum.reverse(String.graphemes(text), shown)}
      {:key, "backspace", _name}, [_last | shown] -> {:cont, shown}
      {:key, "backspace", _name}, [] -> {:cont, []}
      _other, _shown -> {:halt, nil}
    end)
    |> then(&(&1 && &1 |> Enum.reverse() |> Enum.join()))
  end

  # The keys of a typing run into `target` as steps: text typed in a row as one `type`,
  # keys `press`, an input method's edits `compose`.
  defp keystrokes(keys, target) do
    keys
    |> Enum.chunk_by(&match?({:text, _}, &1))
    |> Enum.flat_map(fn
      [{:text, _} | _] = texts -> [step("type", %{"text" => Enum.map_join(texts, &elem(&1, 1))})]
      presses -> Enum.map(presses, &keystroke_step(&1, target))
    end)
  end

  defp keystroke_step({:key, _key, name}, _target), do: step("press", %{"key" => name})

  defp keystroke_step({:compose, "mark", "" = _cancelled}, target),
    do: step("compose", %{"target" => target, "cancel" => true})

  defp keystroke_step({:compose, "mark", text}, target),
    do: step("compose", %{"target" => target, "text" => text})

  defp keystroke_step({:compose, "commit", text}, target),
    do: step("compose", %{"target" => target, "text" => text, "commit" => true})

  defp keystroke_step({:compose, "keep", _text}, target),
    do: step("compose", %{"target" => target, "commit" => true})

  defp with_window_step(%{"args" => args} = step, run),
    do: %{step | "args" => with_window(args, run)}

  defp reverses?(sum, delta), do: sum * delta < 0

  # A step after the key step written last: that key is down while it runs, and comes up
  # in a step of its own.
  defp push(%{open: %{}} = state, step), do: state |> leave_down() |> push(step)

  defp push(state, step) do
    select =
      case state.select do
        %{since: since} = select when since + 1 <= @select_steps -> %{select | since: since + 1}
        _expired -> nil
      end

    %{state | steps: [step | state.steps], select: select}
  end

  # The key step written last leaves its key down: it comes up in a step of its own.
  defp leave_down(%{open: %{key: name}, steps: [%{"args" => args} = newest | earlier]} = state) do
    newest = %{newest | "args" => Map.put(args, "release", false)}
    %{state | open: nil, steps: [newest | earlier], down: down_mark(state.down, name, :explicit)}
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
