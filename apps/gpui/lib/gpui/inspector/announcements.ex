defmodule GPUI.Inspector.Announcements do
  @moduledoc """
  What a screen reader would announce from the application's live regions, recorded
  continuously for `GPUI.Inspector.announcements/2` and `expect announced:`.

  A live region is an element with `accessibility_live` (`"polite"` or `"assertive"`)
  or the `status` role (polite). Screen readers announce a region when its accessible
  name changes: its `accessibility_label`, which a live region without one takes from
  the text inside it. One process per runtime subscribes to its updates and compares
  every window's live regions after each one, so no change is missed between two
  inspector calls; it starts with the inspector endpoint (`GPUI_INSPECT=1`) or with the
  first call that reads it, and stops with the runtime.

  As screen readers do, it announces a region whose text changes while it is rendered
  (to a non-empty text), not a region that appears with its text already in it, nor
  the text a region has when recording starts: render the region empty and change its
  text. Regions are told apart by their `id` (else their tree position). One-off
  announcements (`GPUI.Runtime.announce/4`) are recorded as they are made, with no
  region: no `id`, `role` or `previous`.

  Each announcement has a rising `seq`, the `time` (UTC, ISO 8601), the `politeness`,
  the `text` and the `previous` text, the `window` and the region's `id` and `role`.
  The last #{500} are kept.
  """

  use GenServer

  alias GPUI.Runtime

  @limit 500

  @doc "The recorder for `runtime`, started when there is none."
  @spec ensure_started(GenServer.server()) :: pid()
  def ensure_started(runtime) do
    runtime = GenServer.whereis(runtime) || raise ArgumentError, "no runtime #{inspect(runtime)}"

    case GenServer.start(__MODULE__, runtime, name: name(runtime)) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  defp name(runtime), do: {:global, {__MODULE__, runtime}}

  @doc """
  Announcements recorded for `runtime`, oldest first: `%{announcements: [...], mark:
  seq}` where `mark` is the latest `seq` (pass it as `since:` to get only newer ones).
  Options: `since:` a mark, `window:` one window's, `clear: true` forgets them all once
  returned.
  """
  @spec list(GenServer.server(), keyword()) :: %{announcements: [map()], mark: non_neg_integer()}
  def list(runtime, opts \\ []) do
    runtime |> ensure_started() |> GenServer.call({:list, opts})
  end

  @impl GenServer
  def init(runtime) do
    Process.monitor(runtime)

    {:ok, %{runtime: runtime, regions: %{}, revision: 0, log: :queue.new(), size: 0, seq: 0},
     {:continue, :subscribe}}
  end

  # The runtime may still be starting (the endpoint starts this from its init): subscribe
  # once it answers, taking what is on screen then, and its revision, in the same step as
  # the starting point. Updates at or below that revision are already in it.
  @impl GenServer
  def handle_continue(:subscribe, state) do
    case Runtime.subscribe_snapshot(state.runtime) do
      {:ok, snapshot, revision} ->
        {:noreply, %{state | regions: regions(snapshot), revision: revision}}

      {:error, _reason} ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_call({:list, opts}, _from, state) do
    since = opts[:since] || 0
    window = opts[:window]

    announcements =
      for entry <- :queue.to_list(state.log),
          entry.seq > since,
          is_nil(window) or entry.window == window,
          do: entry

    reply = %{announcements: announcements, mark: state.seq}

    if opts[:clear],
      do: {:reply, reply, %{state | log: :queue.new(), size: 0}},
      else: {:reply, reply, state}
  end

  @impl GenServer
  def handle_info(
        {:gpui, runtime, %Runtime.Update{revision: revision}},
        %{runtime: runtime, revision: seen} = state
      )
      when revision <= seen,
      do: {:noreply, state}

  def handle_info(
        {:gpui, runtime,
         %Runtime.Update{snapshot: snapshot, revision: revision, announcements: announced}},
        %{runtime: runtime} = state
      ) do
    current = regions(snapshot)
    time = DateTime.utc_now() |> DateTime.to_iso8601()

    one_off =
      Enum.map(announced, fn %{window: window, text: text, politeness: politeness} ->
        %{window: window, text: text, politeness: Atom.to_string(politeness)}
      end)

    state =
      current
      |> changes(state.regions)
      |> Enum.concat(one_off)
      |> Enum.reduce(state, &record(&2, Map.put(&1, :time, time)))

    {:noreply, %{state | regions: current, revision: revision}}
  end

  def handle_info({:DOWN, _ref, :process, runtime, _reason}, %{runtime: runtime} = state),
    do: {:stop, :normal, state}

  def handle_info(_other, state), do: {:noreply, state}

  defp record(state, announcement) do
    seq = state.seq + 1
    log = :queue.in(Map.put(announcement, :seq, seq), state.log)

    if state.size >= @limit,
      do: %{state | log: :queue.drop(log), seq: seq},
      else: %{state | log: log, size: state.size + 1, seq: seq}
  end

  @doc false
  # What a screen reader announces going from the `before` live regions to `now` (each
  # as `regions/1` gives them): the regions still there whose text changed to some.
  @spec changes(map(), map()) :: [map()]
  def changes(now, before) do
    for {key, region} <- Enum.sort_by(now, fn {_key, region} -> region.order end),
        %{text: previous} <- [before[key]],
        region.text != previous,
        region.text != "" do
      region |> Map.delete(:order) |> Map.put(:previous, previous)
    end
  end

  @doc false
  # Every window's live regions, keyed by `{window, id or tree position}`: politeness,
  # text, id, role and tree position (`order`).
  @spec regions(GPUI.Snapshot.t() | map()) :: map()
  def regions(%{windows: windows}) do
    for window <- windows,
        tree = get_in(window, [Access.key(:root), Access.key(:tree)]),
        tree != nil,
        {region, index} <- live(tree),
        into: %{} do
      key = {window.id, region.id || index}
      {key, Map.merge(region, %{window: window.id, order: index})}
    end
  end

  defp live(tree) do
    {_next, found} = walk(tree, 0, [])
    Enum.reverse(found)
  end

  defp walk(%{type: type, attrs: attrs, children: children}, index, found) do
    found =
      case politeness(attrs) do
        nil -> found
        politeness -> [{region(type, attrs, children, politeness), index} | found]
      end

    # Numbered as the native renderer numbers the tree: a <text> element's own string is
    # part of it.
    if type == :text,
      do: {index + 1, found},
      else:
        Enum.reduce(children, {index + 1, found}, fn child, {at, acc} -> walk(child, at, acc) end)
  end

  defp walk(text, index, found) when is_binary(text) or is_number(text) or is_atom(text),
    do: {index + 1, found}

  defp walk(_other, index, found), do: {index, found}

  defp politeness(attrs) do
    case {attrs[:accessibility_live], attrs[:accessibility_role]} do
      {live, _role} when live in ["polite", "assertive", :polite, :assertive] -> to_string(live)
      {_live, role} when role in ["status", :status] -> "polite"
      _none -> nil
    end
  end

  defp region(type, attrs, children, politeness) do
    text =
      case attrs[:accessibility_label] do
        label when is_binary(label) and label != "" -> label
        _none -> children |> Enum.map_join(" ", &text/1) |> squish()
      end

    %{
      politeness: politeness,
      text: text,
      id: attrs[:id],
      role: to_string(attrs[:accessibility_role] || type)
    }
  end

  defp text(%{children: children}), do: Enum.map_join(children, " ", &text/1)
  defp text(text) when is_binary(text), do: text
  defp text(value) when is_number(value), do: to_string(value)
  defp text(_other), do: ""

  defp squish(text), do: text |> String.split() |> Enum.join(" ")
end
