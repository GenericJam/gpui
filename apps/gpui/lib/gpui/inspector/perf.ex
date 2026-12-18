defmodule GPUI.Inspector.Perf do
  @moduledoc """
  How fast the application draws and how much memory it holds, since a mark: for
  `GPUI.Inspector.perf/2`, `expect perf:` and the steps of a trace.

  Each window's frames are timed natively, from its root view's render to the end of its
  paint (the work a frame costs the app; not the time until the screen shows it), its
  last #{4096} frames kept. Memory is the BEAM's (`:erlang.memory(:total)`) and the whole
  process's resident memory (RSS; the working set on Windows), which includes the BEAM,
  GPUI and the GPU driver's buffers.

  A mark is a named point to measure from, kept per runtime: `mark/3` takes one after a
  full garbage collection, so memory growth since it is what stayed. Mark after warming
  the app up (caches filled, fonts loaded), act, then measure.
  """

  alias GPUI.Inspector.Perf.Marks
  alias GPUI.Runtime

  @slow_ms 16.7
  @mb 1_048_576
  # A frame count no window reaches: what was drawn after it is nothing.
  @latest 0xFFFF_FFFF_FFFF_FFFF

  @typedoc "A point to measure from (`snapshot/2`)."
  @type snapshot :: %{
          at_ms: integer(),
          windows: %{pos_integer() => non_neg_integer()},
          beam_bytes: non_neg_integer(),
          resident_bytes: non_neg_integer() | nil
        }

  @typedoc "One window's frames: count, average, 95th percentile and slowest (ms), slow ones."
  @type frames :: %{
          window: pos_integer(),
          frames: non_neg_integer(),
          avg_ms: float() | nil,
          p95_ms: float() | nil,
          max_ms: float() | nil,
          slow: non_neg_integer()
        }

  @doc "The frame time above which a frame counts as slow, unless told otherwise: #{@slow_ms} ms (60 Hz)."
  @spec slow_ms() :: float()
  def slow_ms, do: @slow_ms

  @doc """
  Where the app is now: each window's frame count, BEAM and resident memory. `gc: true`
  collects every process's garbage first.
  """
  @spec snapshot(GenServer.server(), keyword()) :: snapshot()
  def snapshot(runtime, opts \\ []) do
    if opts[:gc], do: collect_garbage()
    natives = Map.new(window_ids(runtime), &{&1, native(runtime, &1, @latest)})

    %{
      at_ms: System.monotonic_time(:millisecond),
      windows: for({id, %{frames: frames}} <- natives, into: %{}, do: {id, frames}),
      beam_bytes: :erlang.memory(:total),
      resident_bytes: resident(runtime, natives)
    }
  end

  @doc """
  What happened since `since` (a `snapshot/2`, or `nil` for since each window opened):
  each window's frames (`window:` only that one) with frames slower than `slow_ms:`
  counted as slow, and memory now with its growth since then (`gc: true` collects
  garbage first; `memory_at:` a mark's snapshot, taken now after collecting garbage, to
  read memory from instead).
  `memory` says `after_gc: true` when its figures are after a garbage collection.
  Windows that drew nothing are left out with `drawn_only: true`.
  """
  @spec measure(GenServer.server(), snapshot() | nil, keyword()) :: map()
  def measure(runtime, since, opts \\ []) do
    if opts[:gc], do: collect_garbage()
    slow_ms = opts[:slow_ms] || @slow_ms
    ids = if opts[:window], do: [opts[:window]], else: window_ids(runtime)
    natives = Map.new(ids, &{&1, native(runtime, &1, frames_at(since, &1))})

    windows =
      for id <- ids,
          %{durations_ms: durations, dropped: dropped} <- [natives[id]],
          frames = window_frames(id, durations, dropped, slow_ms),
          !opts[:drawn_only] or frames.frames > 0,
          do: frames

    %{
      elapsed_ms: since && System.monotonic_time(:millisecond) - since.at_ms,
      slow_ms: slow_ms,
      windows: windows,
      memory: memory_now(runtime, since, natives, opts)
    }
  end

  defp memory_now(runtime, since, natives, opts) do
    case opts[:memory_at] do
      nil ->
        memory = memory(since, :erlang.memory(:total), resident(runtime, natives))
        if opts[:gc], do: Map.put(memory, :after_gc, true), else: memory

      now ->
        since |> memory(now.beam_bytes, now.resident_bytes) |> Map.put(:after_gc, true)
    end
  end

  defp frames_at(nil, _id), do: 0
  defp frames_at(%{windows: windows}, id), do: Map.get(windows, id, 0)

  defp window_frames(id, durations, dropped, slow_ms),
    do: Map.merge(%{window: id}, stats(durations, slow_ms, dropped))

  @doc """
  Frame statistics of `durations` (ms): count (plus `dropped` frames drawn but no longer
  timed), average, 95th percentile (nearest rank), slowest, and how many took longer than
  `slow_ms`. Times are rounded to 0.01 ms; without frames they are `nil`.
  """
  @spec stats([number()], number(), non_neg_integer()) :: map()
  def stats(durations, slow_ms \\ @slow_ms, dropped \\ 0)

  def stats([], _slow_ms, dropped),
    do: %{frames: dropped, avg_ms: nil, p95_ms: nil, max_ms: nil, slow: 0}

  def stats(durations, slow_ms, dropped) do
    {count, sum, slow} =
      Enum.reduce(durations, {0, 0, 0}, fn ms, {count, sum, slow} ->
        {count + 1, sum + ms, if(ms > slow_ms, do: slow + 1, else: slow)}
      end)

    # Slowest first: the 95th percentile (nearest rank) is `count - rank` from the top.
    [slowest | _] = descending = Enum.sort(durations, :desc)
    rank = max(ceil(count * 0.95), 1)

    %{
      frames: count + dropped,
      avg_ms: round_ms(sum / count),
      p95_ms: round_ms(Enum.at(descending, count - rank)),
      max_ms: round_ms(slowest),
      slow: slow
    }
  end

  defp round_ms(ms), do: Float.round(ms * 1.0, 2)

  defp memory(since, beam, resident) do
    now = %{beam_mb: mb(beam), rss_mb: resident && mb(resident)}

    case since do
      nil ->
        now

      %{beam_bytes: beam_then, resident_bytes: resident_then} ->
        Map.merge(now, %{
          beam_growth_mb: mb(beam - beam_then),
          rss_growth_mb: resident && resident_then && mb(resident - resident_then)
        })
    end
  end

  defp mb(bytes), do: Float.round(bytes / @mb, 2)

  ## Marks

  @doc """
  Takes mark `name` now, after collecting every process's garbage, replacing an earlier
  one of that name. Returns the snapshot.
  """
  @spec mark(GenServer.server(), String.t(), keyword()) :: snapshot()
  def mark(runtime, name, opts \\ []) when is_binary(name) do
    snapshot = snapshot(runtime, Keyword.put_new(opts, :gc, true))
    :ok = Marks.put(runtime, name, snapshot)
    snapshot
  end

  @doc "Mark `name` of `runtime`, if taken."
  @spec get_mark(GenServer.server(), String.t()) :: snapshot() | nil
  def get_mark(runtime, name) when is_binary(name), do: Marks.get(runtime, name)

  ## Expectations

  @limits ~w(max_frame_ms p95_frame_ms avg_frame_ms slow_frames min_frames memory_growth_mb
             beam_growth_mb)

  @doc """
  Checks `limits` (string or atom keys) against what happened since mark `since`
  (default `"default"`): `max_frame_ms`, `p95_frame_ms`, `avg_frame_ms` (each window's
  must be at most this), `slow_frames` (frames over `slow_ms`, all windows together, at
  most), `min_frames` (frames drawn, at least: so a frame limit isn't met by drawing
  nothing), `memory_growth_mb` (resident memory, the BEAM's where the platform doesn't
  report it) and `beam_growth_mb` (growth since the mark, at most; garbage is collected
  first). `window` checks one window. Memory limits need the mark.

  Returns `%{pass: true, assertion: %{perf: limits}, observed: measurement}`; raises
  `ArgumentError` naming each limit exceeded.
  """
  @spec expect(GenServer.server(), map() | keyword(), keyword()) :: map()
  def expect(runtime, limits, opts \\ []) do
    limits = Map.new(limits, fn {key, value} -> {to_string(key), value} end)

    unknown = Map.keys(limits) -- (@limits ++ ~w(since slow_ms))

    if unknown != [] do
      raise ArgumentError,
            "unknown perf limit(s) #{Enum.join(unknown, ", ")}; use #{Enum.join(@limits, ", ")}"
    end

    name = limits["since"] || "default"
    since = get_mark(runtime, name)
    memory? = Map.has_key?(limits, "memory_growth_mb") or Map.has_key?(limits, "beam_growth_mb")

    if memory? and since == nil do
      raise ArgumentError,
            "memory growth needs a mark: take one with perf mark: #{inspect(name)} after " <>
              "warming the app up, then expect perf with since: #{inspect(name)}"
    end

    observed =
      measure(runtime, since,
        window: opts[:window],
        slow_ms: limits["slow_ms"],
        gc: memory?
      )

    case failures(Map.take(limits, @limits), observed) do
      [] ->
        GPUI.Inspector.passed(:perf, limits, observed)

      failed ->
        from = if since, do: "mark #{inspect(name)}", else: "the windows opened"
        raise ArgumentError, "expect perf failed (since #{from}): #{Enum.join(failed, "; ")}"
    end
  end

  @doc """
  The limits `observed` (a `measure/3`) exceeds, each as a sentence; `[]` when it meets
  them all.
  """
  @spec failures(map(), map()) :: [String.t()]
  def failures(limits, observed) do
    Enum.flat_map(Enum.sort(limits), fn {limit, value} -> failure(limit, value, observed) end)
  end

  @window_limits %{
    "max_frame_ms" => :max_ms,
    "p95_frame_ms" => :p95_ms,
    "avg_frame_ms" => :avg_ms
  }

  defp failure(limit, value, observed) when is_map_key(@window_limits, limit) do
    key = @window_limits[limit]

    for %{window: id} = window <- observed.windows,
        ms = window[key],
        ms != nil and ms > value,
        do: "#{limit} #{value}: window #{id} took #{ms} ms (#{describe(window)})"
  end

  defp failure("slow_frames", value, observed) do
    slow = Enum.sum_by(observed.windows, & &1.slow)

    if slow > value,
      do: ["slow_frames #{value}: #{slow} frames took over #{observed.slow_ms} ms"],
      else: []
  end

  defp failure("min_frames", value, observed) do
    drawn = Enum.sum_by(observed.windows, & &1.frames)
    if drawn < value, do: ["min_frames #{value}: #{drawn} frames drawn"], else: []
  end

  defp failure("memory_growth_mb", value, %{memory: memory}) do
    {growth, what} =
      if memory[:rss_growth_mb],
        do: {memory.rss_growth_mb, "resident memory"},
        else: {memory.beam_growth_mb, "BEAM memory"}

    if growth > value,
      do: ["memory_growth_mb #{value}: #{what} grew #{growth} MB (now #{now(memory)})"],
      else: []
  end

  defp failure("beam_growth_mb", value, %{memory: memory}) do
    if memory.beam_growth_mb > value,
      do: ["beam_growth_mb #{value}: BEAM memory grew #{memory.beam_growth_mb} MB"],
      else: []
  end

  defp describe(window),
    do:
      "#{window.frames} frames, avg #{window.avg_ms} ms, p95 #{window.p95_ms} ms, " <>
        "max #{window.max_ms} ms, #{window.slow} slow"

  defp now(%{rss_mb: nil, beam_mb: beam}), do: "BEAM #{beam} MB"
  defp now(%{rss_mb: rss, beam_mb: beam}), do: "#{rss} MB resident, BEAM #{beam} MB"

  ## The display

  defp window_ids(runtime), do: runtime |> Runtime.windows() |> Enum.map(& &1.id)

  defp native(runtime, window_id, since) do
    case Runtime.frame_times(runtime, window_id, since) do
      {:ok, frames} -> frames
      {:error, _unsupported_or_closed} -> nil
    end
  end

  # The process's resident memory, from any window's reply (or asked for directly).
  defp resident(runtime, natives) do
    found = Enum.find_value(natives, fn {_id, native} -> native && native[:resident_bytes] end)

    cond do
      found -> found
      natives == %{} -> (native(runtime, 1, @latest) || %{})[:resident_bytes]
      true -> nil
    end
  end

  defp collect_garbage, do: Enum.each(Process.list(), &:erlang.garbage_collect/1)
end
