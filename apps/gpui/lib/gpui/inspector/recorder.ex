defmodule GPUI.Inspector.Recorder do
  @moduledoc """
  Records a person using the application into a flow (`GPUI.Inspector.Flow`), as a test
  recorder does: start it, use the app with the real mouse and keyboard, stop it, and the
  flow replays what was done with `run_flow` or `mix gpui.smoke`.

  It watches real platform input (`c:GPUI.Display.observe_input/2`: presses, releases,
  wheel turns, keystrokes and files dragged in, never the inspector's own simulated
  input), resolves each against the window as it was drawn when the input arrived, and
  turns it into steps (`GPUI.Inspector.Recording`). Targets are as stable as the window
  allows: the element's `#id`, else its role and accessible name, else its text, else the
  `nth` of its role and name, else the point. System file dialogs a person answers
  become `file_chooser` steps queued before the action that opened them.

  With `:path` the flow is written there whenever it changes, so it survives the app or
  the recording tool being stopped abruptly, and once more on `stop/1`.

  Headless windows get no real input: record with a visible window.
  """

  use GenServer

  alias GPUI.Inspector.{Drawn, Flow, Locator, Model, Recording}
  alias GPUI.Runtime

  @poll_ms 25
  # Models kept per window, newest first, to resolve input against the frame it hit.
  @history 16
  @settle_attempts 10
  # How long a look at a window waits for the frame drawing its tree (`Drawn`).
  @read_ms 200
  @settle_ms 30
  @interactive_roles ~w(button checkbox switch radio tab option menuitem link slider combobox
                        textbox listitem treeitem searchbox spinbutton)
  @pointer_features ~w(click drag_source drop_target pointer focus pan_zoom)

  @doc """
  Starts recording `runtime`'s windows. Options: `:path` (where to write the flow as it
  grows), `:name` (the flow's, default `"recording"`), `:window` (record only this
  window). Fails when the display has no input to observe or runs headless.
  """
  @spec start(GenServer.server(), keyword()) :: {:ok, pid()} | {:error, String.t()}
  def start(runtime, opts \\ []) do
    case GenServer.whereis(runtime) do
      pid when is_pid(pid) ->
        GenServer.start(__MODULE__, Keyword.merge(opts, runtime: pid, owner: self()))

      _ ->
        {:error, "no such runtime: #{inspect(runtime)}"}
    end
  end

  @doc """
  Stops recording and returns `%{name:, steps: [step], path:}`: the flow's steps (string
  keys, as `GPUI.Inspector.Flow.write!/2` takes them) and where it was written, if
  anywhere.
  """
  @spec stop(pid()) :: %{name: String.t(), steps: [map()], path: Path.t() | nil}
  def stop(recorder), do: GenServer.call(recorder, :stop, 30_000)

  @doc "The steps recorded so far, without stopping."
  @spec steps(pid()) :: [map()]
  def steps(recorder), do: GenServer.call(recorder, :steps)

  ## Server

  @impl GenServer
  def init(opts) do
    runtime = Keyword.fetch!(opts, :runtime)

    with :ok <- recordable(runtime),
         {:ok, _} <- Runtime.observe_input(runtime, :start) do
      # Answers given before the recording started belong to no step of it.
      _ = Runtime.native_ui(runtime, :take_answered)
      Process.monitor(runtime)
      owner = Keyword.fetch!(opts, :owner)
      Process.monitor(owner)
      schedule()

      {:ok,
       %{
         runtime: runtime,
         owner: owner,
         name: Keyword.get(opts, :name) || "recording",
         path: opts[:path] && Path.expand(opts[:path]),
         window: opts[:window],
         recording: Recording.new(),
         models: %{},
         history: %{},
         written: nil,
         alive: true
       }
       |> refresh_models()}
    else
      {:error, :unsupported} -> {:stop, "this display has no real input to record"}
      {:error, message} when is_binary(message) -> {:stop, message}
      {:error, reason} -> {:stop, "can't observe input: #{inspect(reason)}"}
    end
  end

  defp recordable(runtime) do
    if GPUI.Inspector.Diagnostics.capabilities(runtime).headless,
      do:
        {:error,
         "the app runs headless: its windows get no real input; record with a visible window"},
      else: :ok
  end

  @impl GenServer
  def handle_call(:steps, _from, state), do: {:reply, Recording.steps(state.recording), state}

  def handle_call(:stop, _from, state) do
    state =
      if state.alive do
        inputs =
          case Runtime.observe_input(state.runtime, :stop) do
            {:ok, inputs} -> inputs
            {:error, _} -> []
          end

        state |> observe(inputs) |> take_answers() |> settle_typing()
      else
        state
      end

    state = save(%{state | alive: false})
    reply = %{name: state.name, steps: Recording.steps(state.recording), path: state.path}
    {:stop, :normal, reply, state}
  end

  @impl GenServer
  def handle_info(:poll, %{alive: true} = state) do
    state =
      case Runtime.observe_input(state.runtime, :drain) do
        {:ok, inputs} -> state |> observe(inputs) |> take_answers() |> refresh_models()
        {:error, _gone} -> state
      end

    schedule()
    {:noreply, save(state)}
  catch
    # The runtime stopped between the poll and the call: what was recorded stays.
    :exit, _reason -> {:noreply, save(%{state | alive: false})}
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({:DOWN, _ref, :process, runtime, _reason}, %{runtime: runtime} = state),
    do: {:noreply, save(%{state | alive: false})}

  # Whoever started the recording is gone (the endpoint, a test): it ends with them.
  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, save(state)}

  # However the recorder ends (stopped, its owner gone, a crash in a callback), the
  # display stops observing for it.
  @impl GenServer
  def terminate(_reason, %{alive: true, runtime: runtime}) do
    _ = Runtime.observe_input(runtime, :stop)
    :ok
  catch
    :exit, _gone -> :ok
  end

  def terminate(_reason, _state), do: :ok

  defp schedule, do: Process.send_after(self(), :poll, @poll_ms)

  ## Observing

  defp observe(state, inputs) do
    inputs
    |> Enum.filter(&(state.window in [nil, &1.window_id]))
    |> Enum.reduce(state, fn input, state ->
      {model, state} = model_at(state, input.window_id, input.frame)
      observation = resolve(model, input, first_window(state))

      state = if before_flush?(state, observation), do: settle_typing(state), else: state
      %{state | recording: Recording.add(state.recording, observation)}
    end)
  end

  # Anything but more text (or a typed key's release) may end what is being typed: learn
  # what it typed first, unless the input says what the field held when it arrived.
  defp before_flush?(state, observation) do
    Recording.typing?(state.recording) and ends_typing?(state.recording, observation) and
      not Recording.field_value?(state.recording, observation)
  end

  defp ends_typing?(recording, %{kind: :key_up} = up), do: Recording.releases?(recording, up)

  defp ends_typing?(_recording, %{kind: :key, text: text}) when is_binary(text),
    do: String.match?(text, ~r/\p{C}/u)

  defp ends_typing?(_recording, _observation), do: true

  defp take_answers(state) do
    case Runtime.native_ui(state.runtime, :take_answered) do
      {:ok, [_ | _] = answers} ->
        state = settle_typing(state)
        first = first_window(state)

        # A dialog of a window not recorded opened from no recorded step.
        recording =
          answers
          |> Enum.filter(&(state.window in [nil, &1.window_id]))
          |> Enum.reduce(state.recording, fn answer, recording ->
            window = if answer.window_id == first, do: nil, else: answer.window_id
            Recording.add(recording, %{kind: :answer, value: answer.value, window: window})
          end)

        %{state | recording: recording}

      _none ->
        state
    end
  end

  # The window as drawn when the input arrived: the model of that frame when one was kept;
  # else the window now if it is still that frame; else the last one kept from before it
  # (the window now may already show what the input did).
  defp model_at(state, window_id, frame) do
    kept = Map.get(state.history, window_id, [])

    case Enum.find(kept, &(&1.frame == frame)) do
      %{} = model ->
        {model, state}

      nil ->
        now = drawn_model(state.runtime, window_id, nil)
        state = remember(state, window_id, now)
        earlier = Enum.find(kept, &(&1.frame < frame))

        model =
          cond do
            now && now.frame == frame -> now
            earlier -> earlier
            true -> now
          end

        {model, state}
    end
  end

  defp remember(state, _window_id, nil), do: state

  defp remember(state, window_id, model) do
    kept = Map.get(state.history, window_id, [])

    if Enum.any?(kept, &(&1.frame == model.frame)),
      do: state,
      else: put_in(state.history[window_id], Enum.take([model | kept], @history))
  end

  defp refresh_models(state) do
    case Runtime.snapshot(state.runtime) do
      {:ok, snapshot} ->
        models =
          for window <- snapshot.windows, state.window in [nil, window.id], into: %{} do
            {window.id, fresh(state, window)}
          end

        models = Map.reject(models, &is_nil(elem(&1, 1)))

        state =
          Enum.reduce(models, %{state | models: models}, fn {id, model}, state ->
            remember(state, id, model)
          end)

        report_values(state, snapshot)

      _error ->
        state
    end
  end

  # The window now; nil when it can't be read as drawn just now, so nothing is reported
  # from it (input is still resolved against the frames kept in `history`).
  defp fresh(state, window),
    do: drawn_model(state.runtime, window.id, state.models[window.id])

  # What the elements the recording waits on show now.
  defp report_values(state, snapshot) do
    first = snapshot.windows |> List.first() |> then(&(&1 && &1.id))

    recording =
      Enum.reduce(Recording.watching(state.recording), state.recording, fn {window, target},
                                                                           recording ->
        with %{} = model <- state.models[window || first],
             {:ok, element} <- Locator.one(model, target) do
          Recording.add(recording, %{
            kind: :value,
            target: target,
            window: window,
            value: element.value
          })
        else
          _gone -> recording
        end
      end)

    %{state | recording: recording}
  end

  # Waits (briefly) until the input being typed into shows the same text twice running,
  # so the step records what it ended up showing.
  defp settle_typing(state) do
    if Recording.typing?(state.recording),
      do: settle_typing(state, nil, @settle_attempts),
      else: state
  end

  defp settle_typing(state, _previous, 0), do: state

  defp settle_typing(state, previous, attempts) do
    state = %{state | models: %{}} |> refresh_models()
    now = Recording.watching(state.recording) |> Enum.map(&value_of(state, &1))

    if now == previous do
      state
    else
      Process.sleep(@settle_ms)
      settle_typing(state, now, attempts - 1)
    end
  end

  defp value_of(state, {window, target}) do
    with %{} = model <- state.models[window || first_window(state)],
         {:ok, element} <- Locator.one(model, target),
         do: element.value
  end

  defp first_window(state) do
    case Runtime.snapshot(state.runtime) do
      {:ok, %{windows: [first | _]}} -> first.id
      _ -> nil
    end
  end

  # The window as drawn (`Drawn`): `kept` again when it is the same frame of the same tree;
  # nil when the display has no layout or the window couldn't be read as drawn.
  defp drawn_model(runtime, window_id, kept) do
    case {Drawn.read(runtime, window_id, Drawn.budget(@read_ms)), kept} do
      {{:ok, %{layout: %{frame: frame}, version: version}}, %{frame: frame, version: version}} ->
        kept

      {{:ok, %{layout: %{} = layout, tree: tree, version: version}}, _kept} ->
        layout |> Model.build(tree) |> Map.put(:version, version)

      _unread ->
        nil
    end
  end

  defp save(%{path: nil} = state), do: state

  defp save(state) do
    flow = Recording.flow(state.recording, state.name)

    if flow == state.written do
      state
    else
      Flow.write!(state.path, flow)
      %{state | written: flow}
    end
  end

  ## Resolving input against the window

  @doc false
  # An observed input as `GPUI.Inspector.Recording` takes it, resolved against `model`
  # (the window as drawn when it arrived; nil when unknown).
  @spec resolve(map() | nil, map(), pos_integer() | nil) :: map()
  def resolve(model, input, first_window) do
    window = if input.window_id == first_window, do: nil, else: input.window_id
    point = {input.x, input.y}

    base = %{
      kind: String.to_existing_atom(input.kind),
      window: window,
      point: point,
      modifiers: input.modifiers
    }

    case input.kind do
      kind when kind in ["down", "up"] ->
        element = model && pointer_element(model, point)

        Map.merge(base, %{
          field_value: Map.get(input, :value),
          button: input.button,
          clicks: input.clicks,
          target: model && locator(model, element),
          position: element && [input.x - element.x, input.y - element.y],
          element:
            element &&
              %{
                type: element.type,
                value: element.value,
                # Where it is pressed matters: a slider's value, a pan/zoom viewport's
                # double-click zooming around the pointer.
                precise:
                  element.role == "slider" or
                    Enum.any?(element.features, &(&1 in ~w(pointer pan_zoom)))
              }
        })

      "key" ->
        focused = model && focused_element(model)

        Map.merge(base, %{
          key: input.key,
          text: input.text,
          held: Map.get(input, :held, false),
          field_value: Map.get(input, :value),
          focused:
            focused &&
              %{
                target: locator(model, focused),
                editable: focused.editable == true,
                value: focused.value
              }
        })

      "key_up" ->
        Map.put(base, :key, input.key)

      "scroll" ->
        element = model && first_with(model, point, ["pan_zoom", "scroll"])
        # The display reports how far the content moved; a scroll step says where to.
        Map.merge(base, %{
          target: target_or_point(model, element, point),
          position: position(element, point),
          dx: -input.dx,
          dy: -input.dy
        })

      "pinch" ->
        element = model && first_with(model, point, ["pan_zoom"])

        # A pinch zooms around the pointer: where on the viewport matters.
        Map.merge(base, %{
          target: target_or_point(model, element, point),
          position: position(element, point),
          phase: input.key,
          delta: input.dx
        })

      "file_enter" ->
        Map.put(base, :paths, input.paths)

      "file_drop" ->
        element = model && first_with(model, point, "file_drop")
        Map.put(base, :target, target_or_point(model, element, point))

      "file_exit" ->
        base
    end
  end

  defp position(nil, _point), do: nil
  defp position(element, {x, y}), do: [x - element.x, y - element.y]

  defp target_or_point(model, element, {x, y}) do
    (model && locator(model, element)) || [Float.round(x / 1, 1), Float.round(y / 1, 1)]
  end

  # What a press at `point` is aimed at: the topmost element there that takes input, else
  # the topmost element.
  defp pointer_element(model, point) do
    stack = Model.stack(model, point)

    Enum.find(stack, fn element ->
      Enum.any?(element.features, &(&1 in @pointer_features)) or element.editable == true or
        element.role in @interactive_roles
    end) || List.first(stack)
  end

  defp first_with(model, point, features) do
    stack = Model.stack(model, point)

    Enum.find(stack, fn element -> Enum.any?(List.wrap(features), &(&1 in element.features)) end) ||
      List.first(stack)
  end

  defp focused_element(model) do
    model.elements |> Enum.filter(&(&1.focused == true)) |> Enum.max_by(& &1.order, fn -> nil end)
  end

  @doc false
  # The steadiest target naming `element` alone in `model`: its id, its role and name, its
  # text, or the nth of its role and name; nil when none does. An id that looks generated
  # (`Locator.generated_id?/1`) differs on the next run, so anything else naming the
  # element comes first and the id only when nothing does.
  @spec locator(map(), map() | nil) :: String.t() | map() | nil
  def locator(_model, nil), do: nil

  def locator(model, element) do
    case stable_locator(model, element) do
      nil -> if element.id != nil and only?(model, element.id, element), do: element.id
      found -> found
    end
  end

  @doc false
  # As `locator/2`, but never a generated id: nil when only that names the element.
  @spec stable_locator(map(), map()) :: String.t() | map() | nil
  def stable_locator(model, element) do
    role_name =
      if element.role not in [nil, "text"] and element.name not in [nil, ""],
        do: %{"role" => element.role, "name" => element.name, "exact" => true}

    text = if is_binary(element[:text]), do: %{"text" => element.text, "exact" => true}
    id = if not Locator.generated_id?(element.id), do: element.id

    Enum.find([id, role_name, text], &(&1 != nil and only?(model, &1, element))) ||
      nth(model, role_name || text, element)
  end

  defp only?(model, locator, element) do
    match?([%{index: index}] when index == element.index, Locator.all(model, locator))
  rescue
    # A name that reads as a malformed pattern.
    _invalid in [Regex.CompileError, ArgumentError] -> false
  end

  defp nth(_model, nil, _element), do: nil

  defp nth(model, selector, element) do
    case Enum.find_index(Locator.all(model, selector), &(&1.index == element.index)) do
      nil -> nil
      index -> Map.put(selector, "nth", index)
    end
  rescue
    _invalid in [Regex.CompileError, ArgumentError] -> nil
  end
end
