defmodule GPUI.Inspector.Perf.Marks do
  @moduledoc false
  # Perf marks (`GPUI.Inspector.Perf.mark/3`), each runtime's own: an ETS table keyed by
  # {runtime, name}, owned by one process (started with the first mark) that watches the
  # runtimes with marks and drops a runtime's marks when it stops.

  use GenServer

  @table __MODULE__

  @doc "Keeps `snapshot` as mark `name` of `runtime`."
  @spec put(GenServer.server(), String.t(), map()) :: :ok
  def put(runtime, name, snapshot) do
    runtime = GenServer.whereis(runtime) || raise ArgumentError, "no runtime #{inspect(runtime)}"
    keeper = ensure_started()
    :ok = GenServer.call(keeper, {:watch, runtime})
    true = :ets.insert(@table, {{runtime, name}, snapshot})
    :ok
  end

  @doc "Mark `name` of `runtime`, if taken."
  @spec get(GenServer.server(), String.t()) :: map() | nil
  def get(runtime, name) do
    with runtime when is_pid(runtime) <- GenServer.whereis(runtime),
         true <- :ets.whereis(@table) != :undefined,
         [{_key, snapshot}] <- :ets.lookup(@table, {runtime, name}) do
      snapshot
    else
      _none -> nil
    end
  end

  defp ensure_started do
    case GenServer.start(__MODULE__, [], name: __MODULE__) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  @impl GenServer
  def init([]) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    {:ok, MapSet.new()}
  end

  @impl GenServer
  def handle_call({:watch, runtime}, _from, watched) do
    if MapSet.member?(watched, runtime) do
      {:reply, :ok, watched}
    else
      Process.monitor(runtime)
      {:reply, :ok, MapSet.put(watched, runtime)}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, runtime, _reason}, watched) do
    :ets.match_delete(@table, {{runtime, :_}, :_})
    {:noreply, MapSet.delete(watched, runtime)}
  end
end
