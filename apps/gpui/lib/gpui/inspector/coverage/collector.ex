defmodule GPUI.Inspector.Coverage.Collector do
  @moduledoc false
  # Every coverage collection (`GPUI.Inspector.Coverage`), each runtime's own, in one
  # process started with the first: it subscribes to each runtime with collections, scans
  # every update's windows once and applies the update to that runtime's collections.
  #
  # A collection without an owner ends with its runtime; one with an owner (a trace)
  # outlives it, marked `ended`, until the owner stops it or exits.
  #
  # Erlang's `:cover` (`Cover`) is used from this process alone: modules are
  # cover-compiled, and counts read, one request at a time.

  use GenServer

  alias GPUI.Inspector.Coverage
  alias GPUI.Inspector.Coverage.Cover

  @call_timeout 30_000
  # Cover-compiling an application's modules can take a while.
  @start_timeout 300_000

  @doc """
  Starts collection `name` on `runtime`, replacing one of that name; `meta.cover` the
  modules to cover, or nil. Returns what `Cover.start/1` covered (nil without cover).
  """
  @spec start(pid(), String.t(), pid() | nil, map()) :: {:ok, map() | nil} | {:error, String.t()}
  def start(runtime, name, owner, meta),
    do: GenServer.call(ensure_started(), {:start, runtime, name, owner, meta}, @start_timeout)

  @doc """
  Collection `name` of `runtime`, if any, with `cover_analysis`: its `Cover.analyse/1`
  (nil without cover). The same for `drop/2`.
  """
  @spec get(pid(), String.t()) :: map() | nil
  def get(runtime, name), do: call({:get, runtime, name})

  @doc "Removes collection `name` of `runtime` and returns it, if any."
  @spec drop(pid(), String.t()) :: map() | nil
  def drop(runtime, name), do: call({:drop, runtime, name})

  defp call(request) do
    case GenServer.whereis(__MODULE__) do
      nil -> nil
      pid -> GenServer.call(pid, request, @call_timeout)
    end
  end

  defp ensure_started do
    case GenServer.start(__MODULE__, [], name: __MODULE__) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  @impl GenServer
  def init([]), do: {:ok, %{runtimes: %{}, owners: %{}}}

  @impl GenServer
  def handle_call({:start, runtime, name, owner, meta}, _from, state) do
    # Covered first: the counts it starts from are those when the windows are read.
    with {:ok, cover} <- start_cover(meta.cover),
         {:ok, snapshot, revision} <- subscribe(runtime) do
      entry = Map.get_lazy(state.runtimes, runtime, fn -> new_entry(runtime) end)
      {replaced, collections} = Map.pop(entry.collections, name)
      state = forget_owner(state, replaced)
      ref = owner && Process.monitor(owner)
      state = if ref, do: put_in(state.owners[ref], {runtime, name}), else: state

      acc =
        name
        |> Coverage.new(snapshot, %{meta | cover: cover})
        |> Map.merge(%{revision: revision, owner_ref: ref})

      entry = %{entry | collections: Map.put(collections, name, acc)}
      {:reply, {:ok, cover}, put_in(state.runtimes[runtime], entry)}
    else
      {:error, _message} = error -> {:reply, error, state}
    end
  end

  def handle_call({:get, runtime, name}, _from, state) do
    state = catch_up(state, runtime)
    acc = get_in(state.runtimes, [runtime, :collections, name])
    {:reply, acc && analysed(acc), state}
  end

  def handle_call({:drop, runtime, name}, _from, state) do
    state = catch_up(state, runtime)

    case get_in(state.runtimes, [runtime, :collections, name]) do
      nil -> {:reply, nil, state}
      acc -> {:reply, analysed(acc), state |> forget_owner(acc) |> remove(runtime, name)}
    end
  end

  defp start_cover(nil), do: {:ok, nil}
  defp start_cover(modules), do: Cover.start(modules)

  defp subscribe(runtime) do
    case GPUI.Runtime.subscribe_snapshot(runtime) do
      {:ok, snapshot, revision} -> {:ok, snapshot, revision}
      {:error, reason} -> {:error, "can't read the app's windows: #{inspect(reason)}"}
    end
  catch
    :exit, reason -> {:error, "the runtime didn't answer: #{inspect(reason)}"}
  end

  defp analysed(%{meta: %{cover: cover}} = acc),
    do: Map.put(acc, :cover_analysis, cover && Cover.analyse(cover))

  @impl GenServer
  def handle_info({:gpui, runtime, %GPUI.Runtime.Update{} = update}, state) do
    case state.runtimes do
      %{^runtime => %{collections: collections} = entry} when map_size(collections) > 0 ->
        scanned = Coverage.scan(update.snapshot)

        collections =
          Map.new(collections, fn
            {name, %{revision: revision} = acc} when update.revision > revision ->
              {name, Coverage.observe(acc, update.events, scanned)}

            seen ->
              seen
          end)

        {:noreply, put_in(state.runtimes[runtime], %{entry | collections: collections})}

      _none ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.pop(state.owners, ref) do
      {{runtime, name}, owners} ->
        state = %{state | owners: owners}
        {:noreply, remove(state, runtime, name)}

      {nil, _owners} ->
        {:noreply, runtime_down(state, pid)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Every update the runtime published before answering a call is in this mailbox by the
  # time it answers: a read sees what the caller's last action did.
  defp catch_up(state, runtime) do
    case state.runtimes do
      %{^runtime => %{up: true, monitor: monitor}} ->
        try do
          GPUI.Runtime.info(runtime)
          apply_pending(state, runtime)
        catch
          # Gone: its updates are all here, its end on its way.
          :exit, _gone ->
            state = apply_pending(state, runtime)

            receive do
              {:DOWN, ^monitor, :process, ^runtime, _reason} -> runtime_down(state, runtime)
            after
              1_000 -> state
            end
        end

      _other ->
        state
    end
  end

  defp apply_pending(state, runtime) do
    receive do
      {:gpui, ^runtime, %GPUI.Runtime.Update{}} = update ->
        {:noreply, state} = handle_info(update, state)
        apply_pending(state, runtime)
    after
      0 -> state
    end
  end

  defp new_entry(runtime), do: %{monitor: Process.monitor(runtime), collections: %{}, up: true}

  defp forget_owner(state, %{owner_ref: ref}) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    %{state | owners: Map.delete(state.owners, ref)}
  end

  defp forget_owner(state, _acc), do: state

  # Owned collections stay, ended; the others go.
  defp runtime_down(state, runtime) do
    case state.runtimes do
      %{^runtime => entry} ->
        owned =
          for {name, %{owner_ref: ref} = acc} <- entry.collections,
              ref != nil,
              into: %{},
              do: {name, %{acc | ended: "the runtime stopped"}}

        if owned == %{},
          do: %{state | runtimes: Map.delete(state.runtimes, runtime)},
          else: put_in(state.runtimes[runtime], %{entry | collections: owned, up: false})

      _unknown ->
        state
    end
  end

  # The runtime's last collection gone: stop listening to it.
  defp remove(state, runtime, name) do
    entry = state.runtimes[runtime]
    collections = Map.delete(entry.collections, name)

    if collections == %{} do
      Process.demonitor(entry.monitor, [:flush])

      if entry.up do
        try do
          GPUI.Runtime.unsubscribe(runtime)
        catch
          :exit, _gone -> :ok
        end
      end

      %{state | runtimes: Map.delete(state.runtimes, runtime)}
    else
      put_in(state.runtimes[runtime], %{entry | collections: collections})
    end
  end
end
