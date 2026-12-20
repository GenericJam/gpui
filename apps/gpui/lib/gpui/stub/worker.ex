defmodule GPUI.Stub.Worker do
  @moduledoc false
  # One GenServer per active fake. Marks its process dictionary so any callback that
  # re-enters a `GPUI.Stub.call/4` seam raises `GPUI.Stub.ReentryError` instead of
  # deadlocking or looping.

  use GenServer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @spec call(pid(), atom(), list()) ::
          {:reply, term()}
          | :passthrough
          | {:raise, Exception.t(), Exception.stacktrace()}
          | :noproc
  def call(worker, fun, args) do
    GenServer.call(worker, {:call, fun, args}, :infinity)
  catch
    :exit, {:noproc, _} -> :noproc
    :exit, {:normal, _} -> :noproc
    :exit, {:shutdown, _} -> :noproc
  end

  @spec emit(pid(), String.t(), map()) ::
          {:ok, [term()]} | {:error, String.t()} | {:raise, Exception.t(), Exception.stacktrace()}
  def emit(worker, event, args) do
    GenServer.call(worker, {:emit, event, args}, :infinity)
  end

  @impl GenServer
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    module = Keyword.fetch!(opts, :module)
    with_value = Keyword.fetch!(opts, :with)
    Process.put(:"$gpui_stub_in_fake", name)

    case module.init(with_value) do
      {:ok, fake_state} ->
        {:ok, %{name: name, module: module, fake_state: fake_state}}

      {:error, reason} ->
        {:stop, {:init_failed, reason}}

      other ->
        {:stop, {:invalid_init_return, other}}
    end
  end

  @caught_errors [
    GPUI.Stub.ReentryError,
    ArgumentError,
    RuntimeError,
    FunctionClauseError,
    MatchError,
    KeyError
  ]

  @impl GenServer
  def handle_call({:call, fun, args}, _from, state) do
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
  rescue
    exception in @caught_errors ->
      {:reply, {:raise, exception, __STACKTRACE__}, state}
  end

  def handle_call({:emit, event, args}, _from, state) do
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
  rescue
    exception in @caught_errors ->
      {:reply, {:raise, exception, __STACKTRACE__}, state}
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
