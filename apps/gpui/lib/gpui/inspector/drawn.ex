defmodule GPUI.Inspector.Drawn do
  @moduledoc false
  # A window as drawn: its rendered tree with the layout of a frame that drew that very
  # tree. `GPUI.Inspector.Model` matches the two up by tree position, so they must be the
  # same tree: a tree the display took but hasn't drawn yet, or one it took after the frame
  # was read, shifts every position after the change, and laid-out elements would take
  # their neighbours' ids and roles (an icon read as the text field next to it).
  #
  # So a read takes the runtime's revision and the window's tree, waits for the frame that
  # draws the display's latest tree (the one read: the runtime synchronizes a tree to the
  # display before it answers anything else), reads the layout, and takes the revision
  # again. The same revision, synchronized, means no other tree reached the display in
  # between and the layout is that tree's; otherwise it reads again, until its deadline.
  # An application whose tree changes during every read until then gets an error saying
  # so, never a layout matched to another tree.

  alias GPUI.Runtime

  @layout_attempts 20
  @min_frame_wait_ms 100
  @min_reads 3

  @typedoc "A wait: its deadline (monotonic ms) and the timeout to name when it runs out."
  @type budget :: {integer(), non_neg_integer()}

  @typedoc """
  A read: the window (its snapshot entry, tree included), the layout of a frame that drew
  its tree (nil when the display has no layout to inspect) and the runtime revision both
  are of.
  """
  @type t :: %{window: map(), layout: map() | nil, revision: non_neg_integer()}

  @doc "A wait of `timeout` ms from now."
  @spec budget(non_neg_integer()) :: budget()
  def budget(timeout), do: {now() + timeout, timeout}

  @doc """
  How long to wait for a frame within `budget`: what is left of it, but never less than a
  frame of a window that is drawing takes, so a read at the deadline of a window that keeps
  changing still gets its frame rather than an error saying it doesn't draw.
  """
  @spec frame_wait(budget()) :: pos_integer()
  def frame_wait({deadline, _timeout}), do: max(deadline - now(), @min_frame_wait_ms)

  @doc "Window `window_id`'s tree and the layout of a frame that drew it, within `budget`."
  @spec read(GenServer.server(), pos_integer(), budget()) :: {:ok, t()} | {:error, String.t()}
  def read(runtime, window_id, budget), do: read(runtime, window_id, budget, 1, nil)

  defp read(runtime, window_id, {deadline, timeout} = budget, reads, first) do
    before = Runtime.info(runtime)

    with {:ok, window} <- window(runtime, window_id),
         {:ok, layout} <- drawn_layout(runtime, window_id, budget) do
      now = Runtime.info(runtime)

      cond do
        now.revision == before.revision and now.synchronized? ->
          {:ok, %{window: window, layout: layout, revision: now.revision}}

        reads < @min_reads or now() < deadline ->
          read(runtime, window_id, budget, reads + 1, first || before.revision)

        not now.synchronized? ->
          {:error,
           "window #{window_id}'s display hasn't taken the application's latest tree " <>
             "(synchronizing it fails: GPUI.Runtime.info/1 reads synchronized?: false), so " <>
             "its layout can't be matched to the tree"}

        true ->
          {:error,
           "window #{window_id}'s tree changed while each read of its layout waited for " <>
             "its frame, for #{timeout}ms (revisions #{first || before.revision} to " <>
             "#{now.revision}), so its layout couldn't be matched to the tree it drew"}
      end
    end
  end

  defp window(runtime, window_id) do
    case Runtime.snapshot(runtime) do
      {:ok, snapshot} ->
        case Enum.find(snapshot.windows, &(&1.id == window_id)) do
          nil -> {:error, "no window #{window_id}"}
          window -> {:ok, window}
        end

      {:error, reason} ->
        {:error, "no snapshot: #{inspect(reason)}"}
    end
  end

  # The layout once the window drew the display's latest tree; nil when the display has
  # no layout.
  defp drawn_layout(runtime, window_id, budget) do
    with :ok <- await_drawn(runtime, window_id, budget),
         do: read_layout(runtime, window_id, budget, @layout_attempts)
  end

  defp read_layout(runtime, window_id, budget, attempts) do
    case Runtime.inspect_layout(runtime, window_id) do
      {:ok, %{frame: frame, newly_enabled: false} = layout} when frame > 0 ->
        {:ok, layout}

      {:ok, _not_yet} when attempts > 0 ->
        # Recording was just turned on, or no frame has been drawn since: draw one.
        _ = Runtime.request_frame(runtime)

        with :ok <- await_drawn(runtime, window_id, budget) do
          Process.sleep(16)
          read_layout(runtime, window_id, budget, attempts - 1)
        end

      {:ok, layout} ->
        {:ok, layout}

      {:error, :unsupported} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, "layout unavailable: #{inspect(reason)}"}
    end
  end

  # Waits until the window drew the display's latest tree. A window that draws nothing
  # (minimized, or hidden behind others where the system stops its frames) still has the
  # layout of the frame before: an error, rather than that layout as if it were current.
  # A display without frame barriers has only the layout as it stands.
  defp await_drawn(runtime, window_id, {_deadline, timeout} = budget) do
    case Runtime.await_frame(runtime, window_id, frame_wait(budget)) do
      :ok ->
        :ok

      {:error, :unsupported} ->
        :ok

      {:error, :timeout} ->
        {:error,
         "window #{window_id} hadn't drawn its latest change when the #{timeout}ms " <>
           "timeout ran out, so its layout is out of date (is it minimized, or hidden " <>
           "where the system stops drawing it?)"}

      {:error, reason} ->
        {:error, "layout unavailable: window #{window_id}: #{inspect(reason)}"}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
