defmodule GPUI.Stub.Worker do
  @moduledoc false
  # One GenServer per active fake. Marks its process dictionary so any callback that
  # re-enters a `GPUI.Stub.call/4` seam raises `GPUI.Stub.ReentryError` instead of
  # deadlocking or looping. Catches all callback exceptions/throws/exits so a buggy fake
  # returns a clean error without crashing the worker or `GPUI.Stub.Registry`.

  use GenServer

  @drain_timeout 500

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec call(pid(), atom(), list()) ::
          {:reply, term()}
          | :passthrough
          | {:raise, Exception.t(), Exception.stacktrace()}
          | {:error, String.t()}
          | :stopped
  def call(worker, fun, args) do
    GenServer.call(worker, {:call, fun, args}, :infinity)
  catch
    :exit, _reason -> :stopped
  end

  @spec emit(pid(), String.t(), map()) ::
          {:ok, [term()]} | {:error, String.t()} | {:raise, Exception.t(), Exception.stacktrace()}
  def emit(worker, event, args) do
    GenServer.call(worker, {:emit, event, args}, :infinity)
  catch
    :exit, reason -> {:error, "stub worker exited while emitting: #{inspect(reason)}"}
  end

  @doc false
  # Drains already-queued calls before stopping normally so accepted in-flight calls
  # finish cleanly; falls back to terminating the child if it does not finish in time.
  @spec stop_gracefully(pid(), timeout()) :: :ok
  def stop_gracefully(worker, timeout \\ @drain_timeout) when is_pid(worker) do
    try do
      :ok = GenServer.call(worker, :drain_stop, timeout)
    catch
      :exit, _reason ->
        _ = DynamicSupervisor.terminate_child(GPUI.Stub.Workers, worker)
        :ok
    end
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = Keyword.fetch!(opts, :name)
    module = Keyword.fetch!(opts, :module)
    with_value = Keyword.fetch!(opts, :with)
    Process.put(:"$gpui_stub_in_fake", name)

    try do
      case module.init(with_value) do
        {:ok, fake_state} ->
          {:ok, %{name: name, module: module, fake_state: fake_state}}

        {:error, reason} ->
          {:stop, {:init_failed, reason}}

        other ->
          {:stop, {:invalid_init_return, other}}
      end
    catch
      :error, reason ->
        msg = Exception.message(Exception.normalize(:error, reason, __STACKTRACE__))
        {:stop, {:init_failed, msg}}

      :throw, value ->
        {:stop, {:init_failed, "threw #{inspect(value)}"}}

      :exit, reason ->
        {:stop, {:init_failed, "exited #{inspect(reason)}"}}
    end
  end

  @impl GenServer
  def handle_call(:drain_stop, _from, state) do
    {:stop, :normal, :ok, state}
  end

  def handle_call({:call, fun, args}, _from, state) do
    try do
      case state.module.handle_call(fun, args, state.fake_state) do
        {:reply, value, new_fake_state} ->
          {:reply, {:reply, value}, %{state | fake_state: new_fake_state}}

        :passthrough ->
          {:reply, :passthrough, state}

        other ->
          {:reply,
           {:raise,
            ArgumentError.exception(
              "#{inspect(state.module)}.handle_call/3 must return {:reply, value, state} or " <>
                ":passthrough, got: #{inspect(other)}"
            ), []}, state}
      end
    catch
      :error, reason ->
        {:reply, {:raise, Exception.normalize(:error, reason, __STACKTRACE__), __STACKTRACE__},
         state}

      :throw, value ->
        {:reply, {:error, "#{inspect(state.module)}.handle_call/3 threw: #{inspect(value)}"},
         state}

      :exit, reason ->
        {:reply, {:error, "#{inspect(state.module)}.handle_call/3 exited: #{inspect(reason)}"},
         state}
    end
  end

  def handle_call({:emit, event, args}, _from, state) do
    try do
      case state.module.handle_emit(event, args, state.fake_state) do
        {:emit, messages, new_fake_state} when is_list(messages) ->
          {:reply, {:ok, messages}, %{state | fake_state: new_fake_state}}

        {:error, reason} ->
          {:reply, {:error, format_reason(reason)}, state}

        other ->
          {:reply,
           {:error,
            "#{inspect(state.module)}.handle_emit/3 must return {:emit, messages, state} or " <>
              "{:error, reason}, got: #{inspect(other)}"}, state}
      end
    catch
      :error, reason ->
        {:reply, {:raise, Exception.normalize(:error, reason, __STACKTRACE__), __STACKTRACE__},
         state}

      :throw, value ->
        {:reply, {:error, "#{inspect(state.module)}.handle_emit/3 threw: #{inspect(value)}"},
         state}

      :exit, reason ->
        {:reply, {:error, "#{inspect(state.module)}.handle_emit/3 exited: #{inspect(reason)}"},
         state}
    end
  end

  @impl GenServer
  def terminate(_reason, %{module: module, fake_state: fake_state}) do
    if function_exported?(module, :terminate, 1) do
      try do
        module.terminate(fake_state)
      catch
        _kind, _reason -> :ok
      end
    end

    :ok
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
