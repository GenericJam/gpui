defmodule GPUI.Stub.Registry do
  @moduledoc false
  # Owns the `:gpui_stubs` ETS table, registered fake modules, active worker processes,
  # sinks, per-stub call logs (last 200 entries) and control-action log for the recorder.
  # Never turns external JSON strings into atoms: names from outside are looked up in the
  # string-keyed registration map.

  use GenServer

  require Logger

  alias GPUI.Stub.Worker

  @table :gpui_stubs
  @log_limit 200
  @action_limit 200

  @spec table() :: atom()
  def table, do: @table

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec register(module()) :: :ok
  def register(module), do: call!({:register, module})

  @spec unregister(atom() | String.t()) :: :ok
  def unregister(name), do: call!({:unregister, name})

  @spec sink(atom(), pid()) :: :ok
  def sink(name, pid), do: GenServer.call(__MODULE__, {:sink, name, pid})

  @spec enable(atom() | String.t(), term()) :: map()
  def enable(name, with_value), do: call!({:enable, name, with_value})

  @spec emit(atom() | String.t(), String.t(), map()) :: map()
  def emit(name, event, args), do: call!({:emit, name, event, args})

  @spec reset(atom() | String.t()) :: map()
  def reset(name), do: call!({:reset, name})

  @spec reset_all() :: map()
  def reset_all, do: call!(:reset_all)

  @spec list(keyword()) :: [map()]
  def list(opts), do: call!({:list, opts})

  @spec calls(atom() | String.t(), keyword()) :: [map()]
  def calls(name, opts), do: call!({:calls, name, opts})

  @spec record_call(atom(), pos_integer() | pid() | :any, atom(), list(), term()) :: :ok
  def record_call(name, token, fun, args, result) do
    GenServer.call(__MODULE__, {:record_call, name, token, fun, args, result})
  catch
    :exit, _gone -> :ok
  end

  @spec call_mark() :: non_neg_integer()
  def call_mark do
    case :ets.lookup(@table, :call_seq) do
      [{:call_seq, seq}] -> seq
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @spec calls_since(non_neg_integer(), non_neg_integer() | :infinity) :: [map()]
  def calls_since(from_mark, to_mark \\ :infinity) do
    GenServer.call(__MODULE__, {:calls_since, from_mark, to_mark})
  catch
    :exit, _gone -> []
  end

  @spec action_mark() :: non_neg_integer()
  def action_mark do
    GenServer.call(__MODULE__, :action_mark)
  catch
    :exit, _gone -> 0
  end

  @spec actions_since(non_neg_integer()) :: {[map()], non_neg_integer()}
  def actions_since(mark) do
    GenServer.call(__MODULE__, {:actions_since, mark})
  catch
    :exit, _gone -> {[], mark}
  end

  defp call!(request) do
    case GenServer.call(__MODULE__, request, :infinity) do
      {:ok, result} -> result
      {:error, message} -> raise ArgumentError, message
      {:raise, exception, stacktrace} -> reraise exception, stacktrace
    end
  catch
    :exit, {:noproc, _} ->
      raise ArgumentError,
            "GPUI.Stub registry is not running (add {GPUI.Stub, fakes: [...]} to your " <>
              "application's children and run with GPUI_INSPECT=1)"
  end

  @impl GenServer
  def init(opts) do
    tid = :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    :ets.insert(tid, {:call_seq, 0})

    state = %{
      table: tid,
      fakes: %{},
      by_name: %{},
      active: %{},
      sinks: %{},
      sink_monitors: %{},
      worker_monitors: %{},
      logs: %{},
      seq: 0,
      gen: 0,
      actions: [],
      action_seq: 0
    }

    state =
      opts
      |> Keyword.get(:fakes, [])
      |> Enum.reduce(state, fn mod, acc -> register_module!(acc, mod) end)

    env_stubs = Keyword.get_lazy(opts, :env_stubs, fn -> System.get_env("GPUI_STUBS") end)

    case apply_env_stubs(state, env_stubs) do
      {:ok, state} -> {:ok, state}
      {:error, message} -> {:stop, {:invalid_gpui_stubs, message}}
    end
  end

  @impl GenServer
  def handle_call({:register, module}, _from, state) do
    {:reply, {:ok, :ok}, register_module!(state, module)}
  rescue
    error in ArgumentError -> {:reply, {:error, Exception.message(error)}, state}
  end

  def handle_call({:unregister, name}, _from, state) do
    case resolve_fake(state, name) do
      {:ok, fake} ->
        state = stop_active(state, fake.name)
        key = Atom.to_string(fake.name)

        state = %{
          state
          | fakes: Map.delete(state.fakes, key),
            by_name: Map.delete(state.by_name, fake.name),
            logs: Map.delete(state.logs, fake.name)
        }

        {:reply, {:ok, :ok}, state}

      {:error, _} ->
        {:reply, {:ok, :ok}, state}
    end
  end

  def handle_call({:sink, name, pid}, _from, state) do
    state = put_sink(state, name, pid)
    {:reply, :ok, state}
  end

  def handle_call({:enable, name, with_value}, _from, state) do
    with {:ok, fake} <- resolve_fake(state, name),
         {:ok, state, reply} <- activate_fake(state, fake, with_value, true) do
      {:reply, {:ok, reply}, state}
    else
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call({:emit, name, event, args}, _from, state) do
    with {:ok, fake} <- resolve_fake(state, name),
         {:ok, active} <- fetch_active(state, fake),
         {:ok, messages} <- run_emit(active.worker, event, args),
         :ok <- deliver_messages(state, fake.name, messages) do
      action = %{"name" => Atom.to_string(fake.name), "emit" => event, "args" => args}
      state = record_action(state, action)
      {:reply, {:ok, %{name: fake.name, emitted: event, count: length(messages)}}, state}
    else
      {:raise, exception, stacktrace} -> {:reply, {:raise, exception, stacktrace}, state}
      {:error, message} -> {:reply, {:error, message}, state}
    end
  end

  def handle_call({:reset, name}, _from, state) do
    case resolve_fake(state, name) do
      {:ok, fake} ->
        state =
          state
          |> stop_active(fake.name)
          |> clear_log(fake.name)
          |> record_action(%{"name" => Atom.to_string(fake.name), "reset" => true})

        {:reply, {:ok, %{name: fake.name, active: false, reset: true}}, state}

      {:error, message} ->
        {:reply, {:error, message}, state}
    end
  end

  def handle_call(:reset_all, _from, state) do
    names = state.by_name |> Map.keys() |> Enum.sort()

    state =
      Enum.reduce(names, state, fn name, acc ->
        acc |> stop_active(name) |> clear_log(name)
      end)

    state = record_action(state, %{"reset" => true})
    {:reply, {:ok, %{reset: true, stubs: names}}, state}
  end

  def handle_call({:list, opts}, _from, state) do
    clear? = Keyword.get(opts, :clear, false) == true

    case opts[:name] do
      nil ->
        fakes = state.by_name |> Map.values() |> Enum.sort_by(& &1.name)
        {entries, state} = build_list(state, fakes, clear?)
        {:reply, {:ok, entries}, state}

      name ->
        case resolve_fake(state, name) do
          {:ok, fake} ->
            {entries, state} = build_list(state, [fake], clear?)
            {:reply, {:ok, entries}, state}

          {:error, message} ->
            {:reply, {:error, message}, state}
        end
    end
  end

  def handle_call({:calls, name, opts}, _from, state) do
    case resolve_fake(state, name) do
      {:ok, fake} ->
        entries = public_calls(state, fake.name, opts[:fun])
        state = if opts[:clear] == true, do: clear_log(state, fake.name), else: state
        {:reply, {:ok, entries}, state}

      {:error, message} ->
        {:reply, {:error, message}, state}
    end
  end

  def handle_call({:record_call, name, token, fun, args, result}, _from, state) do
    if active_matches?(Map.get(state.active, name), token) do
      seq = state.seq + 1
      :ets.insert(state.table, {:call_seq, seq})

      entry = %{
        seq: seq,
        name: name,
        fun: fun,
        args: args,
        result: result,
        at_ms: System.system_time(:millisecond)
      }

      existing = Map.get(state.logs, name, [])
      updated = [entry | Enum.take(existing, @log_limit - 1)]
      {:reply, :ok, %{state | seq: seq, logs: Map.put(state.logs, name, updated)}}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:calls_since, from_mark, to_mark}, _from, state) do
    entries =
      state.logs
      |> Map.values()
      |> List.flatten()
      |> Enum.filter(&(&1.seq > from_mark and within_upper?(&1.seq, to_mark)))
      |> Enum.sort_by(& &1.seq)
      |> Enum.map(&Map.take(&1, [:name, :fun, :args, :result, :at_ms]))

    {:reply, entries, state}
  end

  def handle_call(:action_mark, _from, state), do: {:reply, state.action_seq, state}

  def handle_call({:actions_since, mark}, _from, state) do
    entries =
      state.actions
      |> Enum.filter(&(&1.seq > mark))
      |> Enum.sort_by(& &1.seq)

    {:reply, {entries, state.action_seq}, state}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    state =
      state
      |> drop_sink_monitor(ref, pid)
      |> drop_worker_monitor(ref, pid)

    {:noreply, state}
  end

  ## Registration and activation

  defp register_module!(state, module) when is_atom(module) do
    unless Code.ensure_loaded?(module) and function_exported?(module, :__stub__, 1) do
      raise ArgumentError,
            "#{inspect(module)} is not a GPUI.Stub module (add `use GPUI.Stub, name: ...`)"
    end

    name = module.__stub__(:name)
    key = Atom.to_string(name)
    fake = %{name: name, module: module}

    %{
      state
      | fakes: Map.put(state.fakes, key, fake),
        by_name: Map.put(state.by_name, name, fake)
    }
  end

  defp resolve_fake(state, name) when is_atom(name) do
    case Map.fetch(state.by_name, name) do
      {:ok, fake} -> {:ok, fake}
      :error -> {:error, unknown_stub_message(state, name)}
    end
  end

  defp resolve_fake(state, name) when is_binary(name) do
    case Map.fetch(state.fakes, name) do
      {:ok, fake} -> {:ok, fake}
      :error -> {:error, unknown_stub_message(state, name)}
    end
  end

  defp resolve_fake(state, other), do: {:error, unknown_stub_message(state, other)}

  defp unknown_stub_message(state, name) do
    "unknown stub #{inspect(name)}#{registered_suffix(state)}"
  end

  defp registered_suffix(state) do
    case state.fakes |> Map.keys() |> Enum.sort() do
      [] -> " (none registered)"
      keys -> " (registered: #{Enum.join(keys, ", ")})"
    end
  end

  defp apply_env_stubs(state, value) when value in [nil, ""], do: {:ok, state}

  defp apply_env_stubs(state, json) when is_binary(json) do
    case decode_env_stubs(json) do
      {:ok, %{} = map} ->
        {known, unknown} = partition_env_stubs(state, map)
        log_unknown_env_stubs(unknown, state)
        activate_env_entries(state, known)

      {:error, message} when map_size(state.fakes) == 0 ->
        Logger.warning("#{message}; ignoring GPUI_STUBS because no fakes are registered")
        {:ok, state}

      {:error, message} ->
        {:error, message}
    end
  end

  defp partition_env_stubs(state, map) do
    {known, unknown} =
      map
      |> Enum.sort_by(fn {name, _with_value} -> name end)
      |> Enum.reduce({[], []}, fn {name, with_value}, {known_acc, unknown_acc} ->
        case resolve_fake(state, name) do
          {:ok, fake} -> {[{fake, with_value} | known_acc], unknown_acc}
          {:error, _msg} -> {known_acc, [name | unknown_acc]}
        end
      end)

    {Enum.reverse(known), Enum.reverse(unknown)}
  end

  defp activate_env_entries(state, entries) do
    Enum.reduce_while(entries, {:ok, state}, fn {fake, with_value}, {:ok, acc} ->
      case activate_fake(acc, fake, with_value, false) do
        {:ok, next, _reply} -> {:cont, {:ok, next}}
        {:error, message} -> {:halt, {:error, "GPUI_STUBS: #{message}"}}
      end
    end)
  end

  defp log_unknown_env_stubs([], _state), do: :ok

  defp log_unknown_env_stubs(names, state) do
    label = if length(names) == 1, do: "stub", else: "stubs"
    joined = Enum.map_join(names, ", ", &inspect/1)

    Logger.warning(
      "GPUI_STUBS: ignoring unregistered #{label} #{joined}#{registered_suffix(state)}"
    )
  end

  defp decode_env_stubs(json) do
    case JSON.decode(json) do
      {:ok, %{} = map} -> {:ok, map}
      {:ok, _other} -> {:error, "GPUI_STUBS must be a JSON object mapping stub names to values"}
      {:error, reason} -> {:error, "GPUI_STUBS is not valid JSON: #{inspect(reason)}"}
    end
  end

  # Initialize the replacement worker BEFORE committing the switch so a failed `init/1`
  # leaves any previously active worker, ETS entry, and log completely intact.
  defp activate_fake(state, fake, with_value, record?) do
    spec =
      Supervisor.child_spec(
        {Worker, [name: fake.name, module: fake.module, with: with_value]},
        id: {Worker, fake.name, make_ref()},
        restart: :temporary
      )

    case DynamicSupervisor.start_child(GPUI.Stub.Workers, spec) do
      {:ok, worker} ->
        gen = state.gen + 1
        ref = Process.monitor(worker)
        :ets.insert(state.table, {{:active, fake.name}, worker, fake.module, with_value, gen})

        {previous, active} = Map.pop(state.active, fake.name)
        state = stop_previous_worker(state, previous)

        active =
          Map.put(active, fake.name, %{worker: worker, ref: ref, with: with_value, gen: gen})

        state =
          %{
            state
            | gen: gen,
              active: active,
              worker_monitors: Map.put(state.worker_monitors, ref, {fake.name, worker})
          }
          |> clear_log(fake.name)

        state =
          if record?,
            do:
              record_action(state, %{"name" => Atom.to_string(fake.name), "with" => with_value}),
            else: state

        reply = %{
          name: fake.name,
          active: true,
          with: with_value,
          doc: fake.module.__stub__(:doc),
          scenarios: fake.module.__stub__(:scenarios)
        }

        {:ok, state, reply}

      {:error, {:init_failed, reason}} ->
        {:error, "stub #{inspect(fake.name)} init failed: #{format_reason(reason)}"}

      {:error, reason} ->
        {:error, "stub #{inspect(fake.name)} could not start: #{format_reason(reason)}"}
    end
  end

  defp stop_active(state, name) do
    :ets.delete(state.table, {:active, name})
    {previous, active} = Map.pop(state.active, name)
    stop_previous_worker(%{state | active: active}, previous)
  end

  defp stop_previous_worker(state, nil), do: state

  defp stop_previous_worker(state, %{worker: worker, ref: ref}) do
    Process.demonitor(ref, [:flush])
    Worker.stop_gracefully(worker)
    %{state | worker_monitors: Map.delete(state.worker_monitors, ref)}
  end

  defp active_matches?(%{}, :any), do: true
  defp active_matches?(%{gen: gen}, token) when is_integer(token), do: gen == token
  defp active_matches?(%{worker: worker}, token) when is_pid(token), do: worker == token
  defp active_matches?(_none, _token), do: false

  defp within_upper?(_seq, :infinity), do: true
  defp within_upper?(seq, to_mark) when is_integer(to_mark), do: seq <= to_mark

  defp fetch_active(state, fake) do
    case Map.fetch(state.active, fake.name) do
      {:ok, active} ->
        {:ok, active}

      :error ->
        {:error, "stub #{inspect(fake.name)} is not active; enable it with `stub` first"}
    end
  end

  defp run_emit(worker, event, args), do: Worker.emit(worker, event, args)

  defp deliver_messages(_state, _name, []), do: :ok

  defp deliver_messages(state, name, messages) do
    case Map.get(state.sinks, name) do
      pid when is_pid(pid) ->
        if Process.alive?(pid) do
          Enum.each(messages, &send(pid, &1))
          :ok
        else
          {:error, "stub #{inspect(name)} sink #{inspect(pid)} is no longer alive"}
        end

      nil ->
        {:error, "stub #{inspect(name)} has no registered sink (call GPUI.Stub.sink/2)"}
    end
  end

  ## Sinks and monitors

  defp put_sink(state, name, pid) do
    state = drop_existing_sink_monitor(state, name)
    ref = Process.monitor(pid)

    %{
      state
      | sinks: Map.put(state.sinks, name, pid),
        sink_monitors: Map.put(state.sink_monitors, ref, {name, pid})
    }
  end

  defp drop_existing_sink_monitor(state, name) do
    case Enum.find(state.sink_monitors, fn {_ref, {n, _pid}} -> n == name end) do
      {ref, _} ->
        Process.demonitor(ref, [:flush])
        %{state | sink_monitors: Map.delete(state.sink_monitors, ref)}

      nil ->
        state
    end
  end

  defp drop_sink_monitor(state, ref, pid) do
    case Map.pop(state.sink_monitors, ref) do
      {nil, monitors} ->
        %{state | sink_monitors: monitors}

      {{name, ^pid}, monitors} ->
        sinks =
          if Map.get(state.sinks, name) == pid,
            do: Map.delete(state.sinks, name),
            else: state.sinks

        %{state | sinks: sinks, sink_monitors: monitors}

      {_other, monitors} ->
        %{state | sink_monitors: monitors}
    end
  end

  defp drop_worker_monitor(state, ref, pid) do
    case Map.pop(state.worker_monitors, ref) do
      {nil, monitors} ->
        %{state | worker_monitors: monitors}

      {{name, ^pid}, monitors} ->
        active =
          case Map.get(state.active, name) do
            %{worker: ^pid} ->
              :ets.delete(state.table, {:active, name})
              Map.delete(state.active, name)

            _other ->
              state.active
          end

        %{state | active: active, worker_monitors: monitors}

      {_other, monitors} ->
        %{state | worker_monitors: monitors}
    end
  end

  ## Logs and status

  defp build_list(state, fakes, clear?) do
    entries =
      Enum.map(fakes, fn fake ->
        active = Map.get(state.active, fake.name)

        %{
          name: fake.name,
          doc: fake.module.__stub__(:doc),
          scenarios: fake.module.__stub__(:scenarios),
          active: active != nil,
          with: active && active.with,
          calls: public_calls(state, fake.name, nil)
        }
      end)

    state =
      if clear?,
        do: Enum.reduce(fakes, state, &clear_log(&2, &1.name)),
        else: state

    {entries, state}
  end

  defp public_calls(state, name, fun_filter) do
    state.logs
    |> Map.get(name, [])
    |> Enum.reverse()
    |> maybe_filter_fun(fun_filter)
    |> Enum.map(&Map.take(&1, [:fun, :args, :result, :at_ms]))
  end

  defp maybe_filter_fun(entries, nil), do: entries

  defp maybe_filter_fun(entries, fun) when is_atom(fun),
    do: Enum.filter(entries, &(&1.fun == fun))

  defp maybe_filter_fun(entries, fun) when is_binary(fun),
    do: Enum.filter(entries, &(Atom.to_string(&1.fun) == fun))

  defp clear_log(state, name), do: %{state | logs: Map.delete(state.logs, name)}

  defp record_action(state, args) do
    seq = state.action_seq + 1
    entry = %{seq: seq, time_ms: System.os_time(:millisecond), args: args}
    actions = [entry | Enum.take(state.actions, @action_limit - 1)]
    %{state | action_seq: seq, actions: actions}
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
