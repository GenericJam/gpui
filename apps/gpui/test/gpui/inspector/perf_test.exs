defmodule GPUI.Inspector.PerfTest do
  # The fake display's frame times and resident memory come from one shared setting.
  use GPUI.Test, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{Flow, Perf, Server}

  @mb 1_048_576

  # The in-memory test display, timing frames as the test says: every frame each window
  # has drawn so far, and the process's resident memory.
  defmodule TimedDisplay do
    @behaviour GPUI.Display

    @impl GPUI.Display
    defdelegate start_link(opts), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate sync(display, snapshot), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate drain_events(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate inject_event(display, event), to: GPUI.Test.Display

    @impl GPUI.Display
    def frame_times(_display, _window_id, since) do
      %{frames: frames, resident: resident} = :persistent_term.get(__MODULE__)

      {:ok,
       %{
         frames: length(frames),
         durations_ms: Enum.drop(frames, since),
         dropped: 0,
         resident_bytes: resident
       }}
    end

    def draw(frames), do: update(&%{&1 | frames: &1.frames ++ frames})
    def resident(bytes), do: update(&%{&1 | resident: bytes})
    defp update(fun), do: :persistent_term.put(__MODULE__, fun.(:persistent_term.get(__MODULE__)))
  end

  defmodule EmptyView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns), do: ~GPUI"<div></div>"
  end

  defmodule EmptyApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args), do: {:ok, [window("Perf", do: root(EmptyView, []))]}
  end

  setup do
    :persistent_term.put(TimedDisplay, %{frames: [], resident: 100 * @mb})
    on_exit(fn -> :persistent_term.erase(TimedDisplay) end)
    %{runtime: start_runtime!(EmptyApp, display: TimedDisplay)}
  end

  describe "stats/3" do
    test "average, nearest-rank 95th percentile, slowest and slow frames" do
      durations = Enum.map(1..20, &(&1 * 1.0))

      assert Perf.stats(durations, 16.7) ==
               %{frames: 20, avg_ms: 10.5, p95_ms: 19.0, max_ms: 20.0, slow: 4}

      # Order doesn't matter; one frame is its own percentile.
      assert %{p95_ms: 19.0} = Perf.stats(Enum.reverse(durations), 16.7)

      assert Perf.stats([7.0], 16.7) == %{
               frames: 1,
               avg_ms: 7.0,
               p95_ms: 7.0,
               max_ms: 7.0,
               slow: 0
             }
    end

    test "frames no longer timed still count; no frames have no times" do
      assert %{frames: 12, max_ms: 3.0} = Perf.stats([1.0, 3.0], 16.7, 10)
      assert Perf.stats([], 16.7) == %{frames: 0, avg_ms: nil, p95_ms: nil, max_ms: nil, slow: 0}

      assert Perf.stats([], 16.7, 4) == %{
               frames: 4,
               avg_ms: nil,
               p95_ms: nil,
               max_ms: nil,
               slow: 0
             }
    end

    test "a frame exactly at the threshold is not slow" do
      assert %{slow: 1} = Perf.stats([16.7, 16.8], 16.7)
    end
  end

  test "perf measures the frames drawn and memory grown since a mark", %{runtime: runtime} do
    TimedDisplay.draw([40.0, 3.0])
    [%{id: window}] = Inspector.windows(runtime)

    # Without a mark: since the window opened, memory without growth.
    assert %{since: nil, windows: [%{window: ^window, frames: 2, max_ms: 40.0, slow: 1}]} =
             report = Inspector.perf(runtime)

    assert report.memory.rss_mb == 100.0
    refute Map.has_key?(report.memory, :rss_growth_mb)

    assert %{mark: "default"} = Inspector.perf(runtime, mark: true)
    TimedDisplay.draw([2.0, 4.0, 6.0])
    TimedDisplay.resident(112 * @mb)

    assert %{since: "default", windows: [%{frames: 3, avg_ms: 4.0, max_ms: 6.0, slow: 0}]} =
             report = Inspector.perf(runtime)

    assert report.memory.rss_growth_mb == 12.0
    assert is_float(report.memory.beam_growth_mb)

    # A named mark measures from its own point.
    Inspector.perf(runtime, mark: "warm")
    TimedDisplay.draw([20.0])

    assert %{windows: [%{frames: 1, slow: 0}], slow_ms: 25} =
             Inspector.perf(runtime, since: "warm", slow_ms: 25)

    assert %{windows: [%{frames: 4}]} = Inspector.perf(runtime)
  end

  test "taking a mark reports the memory the mark holds, after collecting garbage",
       %{runtime: runtime} do
    report = Inspector.perf(runtime, mark: "warm")
    mark = Perf.get_mark(runtime, "warm")

    assert %{after_gc: true, beam_mb: beam_mb, rss_mb: rss_mb} = report.memory
    assert beam_mb == Float.round(mark.beam_bytes / @mb, 2)
    assert rss_mb == Float.round(mark.resident_bytes / @mb, 2)

    refute Map.has_key?(Inspector.perf(runtime).memory, :after_gc)
    assert %{after_gc: true} = Inspector.perf(runtime, gc: true).memory
  end

  test "expect perf passes within its limits and names each one exceeded", %{runtime: runtime} do
    Inspector.perf(runtime, mark: "warm")
    TimedDisplay.draw([5.0, 8.0, 70.0])
    TimedDisplay.resident(130 * @mb)

    assert %{pass: true, observed: %{windows: [%{frames: 3}]}} =
             Inspector.expect(runtime, nil,
               perf: %{max_frame_ms: 80, min_frames: 3, memory_growth_mb: 40, since: "warm"}
             )

    error =
      assert_raise ArgumentError, fn ->
        Inspector.expect(runtime, nil,
          perf: %{
            "max_frame_ms" => 50,
            "slow_frames" => 0,
            "memory_growth_mb" => 20,
            "since" => "warm"
          }
        )
      end

    assert error.message =~ "max_frame_ms 50: window"
    assert error.message =~ "took 70.0 ms"
    assert error.message =~ "slow_frames 0: 1 frames took over 16.7 ms"
    assert error.message =~ "memory_growth_mb 20: resident memory grew 30.0 MB"

    assert_raise ArgumentError, ~r/min_frames 4: 3 frames drawn/, fn ->
      Inspector.expect(runtime, nil, perf: %{min_frames: 4, since: "warm"})
    end
  end

  test "marks are the runtime's and go with it", %{runtime: runtime} do
    Inspector.perf(runtime, mark: "warm")
    assert %{beam_bytes: _} = Perf.get_mark(runtime, "warm")

    # Once the keeper has the runtime's exit, and has handled it, the marks are gone.
    keeper = Process.whereis(GPUI.Inspector.Perf.Marks)
    :erlang.trace(keeper, true, [:receive])
    GenServer.stop(runtime)
    assert_receive {:trace, ^keeper, :receive, {:DOWN, _ref, :process, ^runtime, _reason}}
    :erlang.trace(keeper, false, [:receive])
    :sys.get_state(keeper)
    assert :ets.match(GPUI.Inspector.Perf.Marks, {{runtime, :_}, :_}) == []
  end

  test "memory limits need a mark; unknown limits are named", %{runtime: runtime} do
    assert_raise ArgumentError, ~r/memory growth needs a mark/, fn ->
      Inspector.expect(runtime, nil, perf: %{memory_growth_mb: 10, since: "never"})
    end

    assert_raise ArgumentError, ~r/unknown perf limit\(s\) max_ms/, fn ->
      Inspector.expect(runtime, nil, perf: %{max_ms: 10})
    end
  end

  test "the endpoint's perf and expect perf, and perf marks in flows", %{runtime: runtime} do
    assert %{mark: "start"} = Server.run(runtime, "perf", %{"mark" => "start"})
    TimedDisplay.draw([9.0])

    assert %{windows: [%{frames: 1, max_ms: 9.0}]} =
             Server.run(runtime, "perf", %{"since" => "start"})

    assert %{pass: true} =
             Server.run(runtime, "expect", %{
               "perf" => %{"max_frame_ms" => 10, "since" => "start"}
             })

    assert Flow.replayable?("perf", %{"mark" => "start"})
    refute Flow.replayable?("perf", %{"since" => "start"})
  end
end
