defmodule GPUI.Native.PerfVideoE2ETest do
  # Frame timing, memory and trace video of a real headless window, over its inspector
  # endpoint.
  use ExUnit.Case, async: false

  import GPUI.TestSupport.Desktop.HeadlessProcess, only: [request!: 2, request!: 3]

  alias GPUI.Inspector.{Client, PNG, Trace}
  alias GPUI.TestSupport.Desktop.HeadlessProcess

  @moduletag :e2e
  @moduletag timeout: 240_000

  @count %{"target" => %{"role" => "button", "name" => "Count"}}

  setup do
    id = System.unique_integer([:positive])
    tmp = Path.join(System.tmp_dir!(), "gpui-perf-e2e-#{id}")
    on_exit(fn -> File.rm_rf(tmp) end)
    %{wire: HeadlessProcess.start!("GPUI Perf E2E #{id}", tmp), tmp: tmp}
  end

  test "perf times the frames a window draws and reads the process's memory", %{wire: wire} do
    request!(wire, "settle")
    [%{"id" => window}] = request!(wire, "windows")
    assert %{"mark" => "warm"} = request!(wire, "perf", %{"mark" => "warm"})

    for count <- 1..3 do
      request!(wire, "click", @count)
      request!(wire, "expect", %{"target" => "status", "text" => "Count: #{count}"})
    end

    assert %{"since" => "warm", "windows" => [frames], "memory" => memory} =
             request!(wire, "perf", %{"since" => "warm"})

    # Each click drew the window again at least once, each frame taking some time.
    assert %{"window" => ^window, "frames" => drawn, "max_ms" => max_ms} = frames
    assert drawn >= 3
    assert max_ms > 0 and frames["avg_ms"] <= max_ms and frames["p95_ms"] <= max_ms
    assert memory["rss_mb"] > memory["beam_mb"]
    assert is_number(memory["rss_growth_mb"]) and is_number(memory["beam_growth_mb"])

    assert %{"pass" => true} =
             request!(wire, "expect", %{
               "perf" => %{
                 "since" => "warm",
                 "min_frames" => 3,
                 "max_frame_ms" => 10_000,
                 "memory_growth_mb" => 1_000
               }
             })

    assert {:error, error} =
             Client.request(wire, "expect", %{
               "perf" => %{"since" => "warm", "min_frames" => 100_000}
             })

    assert error =~ "min_frames 100000: #{drawn} frames drawn"
  end

  test "a trace with video records the window into an animated PNG next to its steps",
       %{wire: wire, tmp: tmp} do
    request!(wire, "settle")
    trace = Path.join(tmp, "trace")

    assert %{"video" => true} =
             request!(wire, "trace_start", %{"path" => trace, "video" => true, "fps" => 10})

    # Video samples at 10 fps, not once per inspector command. Keep each visible count
    # on screen until the recorder has captured it before advancing to the next.
    expected =
      for count <- 0..3 do
        if count > 0, do: request!(wire, "click", @count)
        request!(wire, "expect", %{"target" => "status", "text" => "Count: #{count}"})
        path = Path.join(tmp, "count-#{count}.png")
        request!(wire, "screenshot", %{"path" => path})
        pixels = PNG.decode!(File.read!(path)).pixels
        await_video_frame(trace, pixels, System.monotonic_time(:millisecond) + 5_000)
        pixels
      end

    assert %{"video" => video, "files" => files} = request!(wire, "trace_stop")
    assert video == Path.join(trace, "video.png")
    assert "video.png" in files

    # The animation preserves the four observed screen states in order, at the
    # window's size in pixels; extra samples during input are allowed.
    [%{"scale" => scale}] = request!(wire, "windows")
    {width, height} = {round(420 * scale), round(360 * scale)}

    assert {:ok, %{width: ^width, height: ^height, plays: 0, frames: frames}} =
             PNG.decode_animation(File.read!(video))

    assert Enum.all?(frames, &(&1.width == width and &1.height == height and &1.delay_ms > 0))
    assert_frames_in_order(frames, expected)
    refute File.exists?(Path.join(trace, "video"))

    assert {:ok, %{ended: %{"video" => %{"file" => "video.png", "frames" => recorded}}} = read} =
             Trace.read(trace)

    assert recorded == length(frames)

    # Steps carry what they cost; the viewer plays the video beside them.
    assert Enum.any?(read.steps, &match?(%{"perf" => %{"windows" => [%{"frames" => _} | _]}}, &1))
    html = File.read!(Path.join(trace, "index.html"))
    assert html =~ ~s(<img class="video" src="video.png")
    assert html =~ ~s(class="at")
  end

  defp await_video_frame(trace, pixels, deadline) do
    frame =
      trace
      |> Path.join("video/frames.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reverse()
      |> Enum.find_value(fn line ->
        case JSON.decode(line) do
          {:ok, %{"file" => file}} -> file
          _header_or_pending_line -> nil
        end
      end)

    cond do
      frame && PNG.decode!(File.read!(Path.join([trace, "video", frame]))).pixels == pixels ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("trace video did not capture the current screen state")

      true ->
        Process.sleep(10)
        await_video_frame(trace, pixels, deadline)
    end
  end

  defp assert_frames_in_order(_frames, []), do: :ok

  defp assert_frames_in_order(frames, [pixels | expected]) do
    case Enum.drop_while(frames, &(&1.image.pixels != pixels)) do
      [_matched | rest] -> assert_frames_in_order(rest, expected)
      [] -> flunk("encoded trace video omitted or reordered an observed screen state")
    end
  end
end
