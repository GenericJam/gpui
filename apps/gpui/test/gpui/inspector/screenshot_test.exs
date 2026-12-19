defmodule GPUI.Inspector.ScreenshotTest do
  # The display reads what to capture from one shared place.
  use GPUI.Test, async: false

  alias GPUI.Inspector
  alias GPUI.Inspector.{Flow, PNG, Screenshot, Trace}

  @moduletag :capture_log

  # A 20×15-point window at scale 2: 40×30 pixels. The banner is at (4, 3) 6×4 points,
  # pixels 8..19 × 6..13. The edge, (-2, 1) 6×3 points, sticks out of the window's left
  # side: its capture is pixels 0..7 × 2..7, with the nub, (0, 1) 1×1, in its corner.
  @width 40
  @height 30
  @background <<240, 240, 240, 255>>
  @banner {8, 6, 20, 14}

  # Plays the renderer: a fixed layout, and captures of whatever image the test set,
  # cropped as the native display crops (window points times the scale, outward).
  defmodule PictureDisplay do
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
    defdelegate presentation_capabilities(display), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate await_frame(display, window_id, timeout), to: GPUI.Test.Display
    @impl GPUI.Display
    defdelegate frame_token(display, window_id), to: GPUI.Test.Display

    @impl GPUI.Display
    def inspect_layout(_display, window_id) do
      {:ok,
       %{
         window_id: window_id,
         frame: System.unique_integer([:positive, :monotonic]),
         newly_enabled: false,
         width: 20.0,
         height: 15.0,
         elements: [
           element(nil, 1, {0, 0, 20, 15}, 0),
           element("banner", 2, {4, 3, 6, 4}, 1),
           element("card", 3, {2, 9, 10, 5}, 2),
           element("edge", 4, {-2, 1, 6, 3}, 3),
           element("nub", 5, {0, 1, 1, 1}, 4)
         ]
       }}
    end

    @impl GPUI.Display
    def capture_window(_display, _window_id, opts) do
      Process.sleep(:persistent_term.get({__MODULE__, :delay}, 0))
      %{width: width, height: height, pixels: pixels} = current()

      {x0, y0, w, h} =
        case opts[:rect] do
          nil ->
            {0, 0, width, height}

          {x, y, rw, rh} ->
            {left, right} = {max(floor(x * 2), 0), min(ceil((x + rw) * 2), width)}
            {top, bottom} = {max(floor(y * 2), 0), min(ceil((y + rh) * 2), height)}
            {left, top, right - left, bottom - top}
        end

      cropped =
        for row <- y0..(y0 + h - 1),
            into: <<>>,
            do: binary_part(pixels, (row * width + x0) * 4, w * 4)

      {:ok, %{png: PNG.encode(cropped, w, h), width: w, height: h, scale: 2.0}}
    end

    @states %{pause: "paused", resume: "running", finish: "finished"}

    # An animation clock: running, paused or finished, with its caret. Every change is
    # logged; the one the test names fails after taking effect, as a frame timeout would.
    @impl GPUI.Display
    def clock(_display, request) do
      {state, caret} =
        case request do
          :status -> clock_state()
          {action, caret} -> {Map.fetch!(@states, action), Atom.to_string(caret)}
        end

      :persistent_term.put({__MODULE__, :clock}, {state, caret})
      fail = :persistent_term.get({__MODULE__, :fail})

      case request do
        :status ->
          {:ok, %{state: state, now_ms: 0, caret: caret}}

        {action, _caret} ->
          :ets.insert(__MODULE__, {System.unique_integer([:monotonic]), action})

          if action == fail,
            do: {:error, :frame_timeout},
            else: {:ok, %{state: state, now_ms: 0, caret: caret}}
      end
    end

    defp clock_state, do: :persistent_term.get({__MODULE__, :clock})

    # The image now: a fixed one, a different one each capture (in its top-left pixel, or
    # in `rect`), or an animation: different each capture while the clock runs, its end
    # once finished.
    defp current do
      case {:persistent_term.get({__MODULE__, :image}), clock_state()} do
        {:animating, {"finished", _caret}} -> GPUI.Inspector.ScreenshotTest.picture([])
        {moving, _clock} when moving in [:changing, :animating] -> frame({0, 0, 1, 1})
        {{:changing, rect}, _clock} -> frame(rect)
        {image, _clock} -> image
      end
    end

    defp frame(rect) do
      counter = :persistent_term.get({__MODULE__, :counter})
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)
      GPUI.Inspector.ScreenshotTest.picture([{rect, <<rem(n, 256), 0, 0, 255>>}])
    end

    defp element(id, index, {x, y, w, h}, order),
      do: %{
        id: id,
        index: index,
        tag: "div",
        x: x / 1,
        y: y / 1,
        width: w / 1,
        height: h / 1,
        order: order,
        features: []
      }
  end

  defmodule PictureView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div>
        <div id="banner"></div>
        <div id="card"></div>
        <div id="edge"><div id="nub"></div></div>
      </div>
      """
    end
  end

  defmodule PictureApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args), do: {:ok, [window("Picture", do: root(PictureView, []))]}
  end

  @doc false
  # The window's picture: the background with `rects` ({x0, y0, x1, y1} pixels) filled.
  def picture(rects) do
    pixels =
      for y <- 0..(@height - 1), x <- 0..(@width - 1), into: <<>>, do: color(rects, x, y)

    %{width: @width, height: @height, pixels: pixels}
  end

  defp color(rects, x, y) do
    Enum.find_value(rects, @background, fn {{x0, y0, x1, y1}, color} ->
      if x >= x0 and x < x1 and y >= y0 and y < y1, do: color
    end)
  end

  defp show(image), do: :persistent_term.put({PictureDisplay, :image}, image)

  setup do
    # Expanded as the assertion reports it (`c:/Users/...` rather than `C:\Users\...` on Windows).
    dir =
      Path.join(System.tmp_dir!(), "gpui-screenshot-test-#{System.unique_integer([:positive])}")
      |> Path.expand()

    on_exit(fn -> File.rm_rf(dir) end)
    :persistent_term.put({PictureDisplay, :counter}, :counters.new(1, []))
    :persistent_term.put({PictureDisplay, :clock}, {"running", "initial"})
    :persistent_term.put({PictureDisplay, :fail}, nil)
    :persistent_term.put({PictureDisplay, :delay}, 0)
    :ets.new(PictureDisplay, [:named_table, :public, :ordered_set])
    show(picture([{@banner, <<30, 90, 200, 255>>}]))
    runtime = start_runtime!(PictureApp, display: PictureDisplay)

    %{
      runtime: runtime,
      dir: dir,
      opts: [dir: Path.join(dir, "baselines")],
      ctx: [results_dir: Path.join(dir, "results"), timeout: 600]
    }
  end

  # PictureDisplay captures at scale 2.
  defp baseline(dir, name),
    do: Path.join([dir, "baselines", "#{name}-#{Screenshot.platform()}@2x.png"])

  describe "the assertion" do
    test "writes a missing baseline and fails; then an unchanged window passes",
         %{runtime: runtime, dir: dir, opts: opts, ctx: ctx} do
      error =
        assert_raise ArgumentError, fn ->
          Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx)
        end

      path = baseline(dir, "home")
      assert error.message =~ "there was no baseline"
      assert error.message =~ path
      assert %{width: @width, height: @height, pixels: pixels} = PNG.decode!(File.read!(path))
      assert pixels == picture([{@banner, <<30, 90, 200, 255>>}]).pixels

      assert %{
               pass: true,
               assertion: %{screenshot: "home"},
               baseline: ^path,
               updated: false,
               observed: %{diff_pixels: 0, width: @width, height: @height}
             } = Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx)
    end

    test "a baseline made at another display scale is not compared with this one's capture",
         %{runtime: runtime, dir: dir, opts: opts, ctx: ctx} do
      # A 1× baseline of the same window: half the pixels each way.
      one_x = Path.join([dir, "baselines", "home-#{Screenshot.platform()}.png"])
      File.mkdir_p!(Path.dirname(one_x))
      File.write!(one_x, PNG.encode(:binary.copy(@background, 20 * 15), 20, 15))

      error =
        assert_raise ArgumentError, fn ->
          Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx)
        end

      assert error.message =~ "there was no baseline"
      assert error.message =~ baseline(dir, "home")
      assert File.exists?(one_x)
    end

    test "a changed window fails with the expected, actual and diff images; masking the change passes",
         %{runtime: runtime, dir: dir, opts: opts, ctx: ctx} do
      File.mkdir_p!(Path.join(dir, "baselines"))
      File.write!(baseline(dir, "home"), PNG.encode(picture([]).pixels, @width, @height))

      # 12×8 banner pixels now differ, everything else is the same.
      error =
        assert_raise ArgumentError, fn ->
          Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx)
        end

      results = Path.join(dir, "results")
      assert error.message =~ "96 pixels (8.00%) differ from the baseline, 0 allowed"

      for kind <- ~w(expected actual diff) do
        assert error.message =~ Path.join(results, "home-#{kind}.png")
      end

      assert File.read!(Path.join(results, "home-expected.png")) ==
               File.read!(baseline(dir, "home"))

      assert PNG.decode!(File.read!(Path.join(results, "home-actual.png"))).pixels ==
               picture([{@banner, <<30, 90, 200, 255>>}]).pixels

      diff = PNG.decode!(File.read!(Path.join(results, "home-diff.png")))
      assert pixel(diff, {8, 6}) == <<255, 0, 0, 255>>
      assert pixel(diff, {19, 13}) == <<255, 0, 0, 255>>
      # Elsewhere a faded copy of the expected: nearly white.
      assert <<v, v, v, 255>> = pixel(diff, {0, 0})
      assert v > 240

      # In window points, scaled by the capture's 2.
      assert %{pass: true} =
               Inspector.expect(runtime, nil, [screenshot: "home", mask: ["banner"]] ++ opts, ctx)

      # Enough slack passes too: as a count, or as a ratio of the 1200 pixels.
      assert %{pass: true, observed: %{diff_pixels: 96}} =
               Inspector.expect(
                 runtime,
                 nil,
                 [screenshot: "home", max_diff_pixels: 96] ++ opts,
                 ctx
               )

      assert %{pass: true} =
               Inspector.expect(
                 runtime,
                 nil,
                 [screenshot: "home", max_diff_pixel_ratio: 0.08] ++ opts,
                 ctx
               )

      # With both, the smaller one counts.
      assert_raise ArgumentError, ~r/96 pixels .* 95 allowed/, fn ->
        Inspector.expect(
          runtime,
          nil,
          [screenshot: "home", max_diff_pixels: 95, max_diff_pixel_ratio: 0.5] ++ opts,
          ctx
        )
      end
    end

    test "an element's screenshot, masked in its own pixels", %{
      runtime: runtime,
      opts: opts,
      ctx: ctx
    } do
      assert_raise ArgumentError, ~r/no baseline/, fn ->
        Inspector.expect(runtime, "card", [screenshot: "card", mask: ["banner"]] ++ opts, ctx)
      end

      # The card (2, 9) 10×5 points: 20×10 pixels; the banner ends above it, nothing masked.
      assert %{pass: true, observed: %{width: 20, height: 10}} =
               Inspector.expect(runtime, "card", [screenshot: "card"] ++ opts, ctx)

      show(picture([{{4, 18, 10, 20}, <<0, 0, 0, 255>>}]))

      assert_raise ArgumentError, ~r/12 pixels/, fn ->
        Inspector.expect(runtime, "card", [screenshot: "card"] ++ opts, ctx)
      end
    end

    test "update mode rewrites a baseline that doesn't match, and writes a missing one",
         %{runtime: runtime, dir: dir, opts: opts, ctx: ctx} do
      path = baseline(dir, "home")

      assert %{pass: true, updated: true} =
               Inspector.expect(runtime, nil, [screenshot: "home", update: true] ++ opts, ctx)

      first = File.read!(path)
      show(picture([]))

      System.put_env("GPUI_UPDATE_SCREENSHOTS", "1")

      try do
        assert %{pass: true, updated: true} =
                 Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx)
      after
        System.delete_env("GPUI_UPDATE_SCREENSHOTS")
      end

      refute File.read!(path) == first
      assert PNG.decode!(File.read!(path)).pixels == picture([]).pixels

      # A match leaves the baseline as it is.
      assert %{pass: true, updated: false} =
               Inspector.expect(runtime, nil, [screenshot: "home", update: true] ++ opts, ctx)
    end

    test "a capture of another size fails, saying so", %{
      runtime: runtime,
      dir: dir,
      opts: opts,
      ctx: ctx
    } do
      File.mkdir_p!(Path.join(dir, "baselines"))
      File.write!(baseline(dir, "home"), PNG.encode(:binary.copy(@background, 12), 4, 3))

      assert_raise ArgumentError, ~r/the capture is 40×30 pixels, the baseline 4×3/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx)
      end

      refute File.exists?(Path.join([dir, "results", "home-diff.png"]))
    end

    test "a window that never stops changing fails, saying so", %{
      runtime: runtime,
      opts: opts,
      ctx: ctx
    } do
      show(:changing)

      assert_raise ArgumentError, ~r/never looked the same twice in a row/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "busy"] ++ opts, ctx)
      end
    end

    test "animations are finished for the capture, and the clock put back after",
         %{runtime: runtime, dir: dir, opts: opts, ctx: ctx} do
      show(:animating)

      assert_raise ArgumentError, ~r/never looked the same twice/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "moving", animations: "allow"] ++ opts, ctx)
      end

      assert_raise ArgumentError, ~r/no baseline/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "moving"] ++ opts, ctx)
      end

      assert PNG.decode!(File.read!(baseline(dir, "moving"))).pixels == picture([]).pixels
      assert %{pass: true} = Inspector.expect(runtime, nil, [screenshot: "moving"] ++ opts, ctx)
      assert :persistent_term.get({PictureDisplay, :clock}) == {"running", "initial"}

      # A paused clock stays paused, its caret as it was.
      Inspector.clock(runtime, :pause, caret: :initial)
      assert %{pass: true} = Inspector.expect(runtime, nil, [screenshot: "moving"] ++ opts, ctx)
      assert :persistent_term.get({PictureDisplay, :clock}) == {"paused", "initial"}
    end

    test "assertions running at once take turns with the clock, each putting it back",
         %{runtime: runtime, opts: opts, ctx: ctx} do
      assert_raise ArgumentError, ~r/no baseline/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx)
      end

      :ets.delete_all_objects(PictureDisplay)
      :persistent_term.put({PictureDisplay, :delay}, 40)

      1..3
      |> Enum.map(fn _ ->
        Task.async(fn -> Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx) end)
      end)
      |> Enum.each(&assert(%{pass: true} = Task.await(&1, 10_000)))

      changes = PictureDisplay |> :ets.tab2list() |> Enum.map(&elem(&1, 1))
      assert changes == List.flatten(List.duplicate([:finish, :resume], 3))
      assert :persistent_term.get({PictureDisplay, :clock}) == {"running", "initial"}
    end

    test "a clock change that fails part-way is undone", %{runtime: runtime, opts: opts, ctx: ctx} do
      :persistent_term.put({PictureDisplay, :fail}, :finish)

      assert_raise ArgumentError, ~r/clock :finish failed/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "home"] ++ opts, ctx)
      end

      assert :persistent_term.get({PictureDisplay, :clock}) == {"running", "initial"}
    end

    test "what changes under a mask doesn't keep the window from being stable",
         %{runtime: runtime, dir: dir, opts: opts, ctx: ctx} do
      show({:changing, @banner})

      assert_raise ArgumentError, ~r/never looked the same twice/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "busy"] ++ opts, ctx)
      end

      masked = [screenshot: "busy", mask: ["banner"]] ++ opts

      assert_raise ArgumentError, ~r/no baseline/, fn ->
        Inspector.expect(runtime, nil, masked, ctx)
      end

      assert %{pass: true} = Inspector.expect(runtime, nil, masked, ctx)

      # The baseline holds the mask, not what was under it.
      baseline = PNG.decode!(File.read!(baseline(dir, "busy")))
      assert pixel(baseline, {8, 6}) == <<255, 0, 255, 255>>
    end

    test "masks line up in an element partly outside the window",
         %{runtime: runtime, opts: opts, ctx: ctx} do
      show(picture([]))
      edge = [screenshot: "edge"] ++ opts

      assert_raise ArgumentError, ~r/no baseline/, fn ->
        Inspector.expect(runtime, "edge", edge, ctx)
      end

      assert %{pass: true, observed: %{width: 8, height: 6}} =
               Inspector.expect(runtime, "edge", edge, ctx)

      # The nub's 2×2 pixels change: masking the nub hides exactly them.
      show(picture([{{0, 2, 2, 4}, <<0, 0, 0, 255>>}]))

      assert_raise ArgumentError, ~r/4 pixels/, fn ->
        Inspector.expect(runtime, "edge", edge, ctx)
      end

      assert %{pass: true} = Inspector.expect(runtime, "edge", edge ++ [mask: ["nub"]], ctx)
    end

    test "names are file names, and options are checked", %{runtime: runtime, opts: opts} do
      assert_raise ArgumentError, ~r/screenshot name/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "../home"] ++ opts)
      end

      assert_raise ArgumentError, ~r/threshold/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "home", threshold: 2] ++ opts)
      end

      assert_raise ArgumentError, ~r/animations is one of disabled, allow/, fn ->
        Inspector.expect(runtime, nil, [screenshot: "home", animations: "paused"] ++ opts)
      end
    end
  end

  test "baselines are per platform, under GPUI_SCREENSHOTS_DIR or test/screenshots" do
    platform = Screenshot.platform()
    assert platform in ~w(darwin linux windows)

    assert Screenshot.baseline_path("home.png") ==
             Path.expand("test/screenshots/home-#{platform}.png")

    # Per display scale: a capture at 2 has twice the pixels each way.
    assert Screenshot.baseline_path("home", nil, 1.0) ==
             Path.expand("test/screenshots/home-#{platform}.png")

    assert Screenshot.baseline_path("home", nil, 2.0) ==
             Path.expand("test/screenshots/home-#{platform}@2x.png")

    assert Screenshot.baseline_path("home", "ui", 1.5) ==
             Path.expand("ui/home-#{platform}@1.5x.png")

    System.put_env("GPUI_SCREENSHOTS_DIR", "/tmp/shots")

    try do
      assert Screenshot.baseline_path("home") == Path.expand("/tmp/shots/home-#{platform}.png")
      assert Screenshot.baseline_path("home", "ui") == Path.expand("ui/home-#{platform}.png")
    after
      System.delete_env("GPUI_SCREENSHOTS_DIR")
    end
  end

  describe "compare/3" do
    test "counts pixels whose color distance passes the threshold" do
      expected = PNG.encode(picture([]).pixels, @width, @height)
      # One pixel slightly darker, one black.
      actual =
        PNG.encode(
          picture([{{0, 0, 1, 1}, <<232, 232, 232, 255>>}, {{5, 5, 6, 6}, <<0, 0, 0, 255>>}]).pixels,
          @width,
          @height
        )

      assert {:ok, %{pass: false, diff_pixels: 1, diff_ratio: ratio, diff_png: diff}} =
               Screenshot.compare(expected, actual)

      assert ratio == 1 / 1200
      assert pixel(PNG.decode!(diff), {5, 5}) == <<255, 0, 0, 255>>
      assert {:ok, %{diff_pixels: 2}} = Screenshot.compare(expected, actual, threshold: 0)

      assert {:ok, %{diff_pixels: 0, pass: true, diff_png: nil}} =
               Screenshot.compare(expected, actual, threshold: 1)

      # Semi-transparent pixels count as blended over white.
      faint = PNG.encode(picture([{{0, 0, 1, 1}, <<0, 0, 0, 8>>}]).pixels, @width, @height)
      assert {:ok, %{diff_pixels: 0}} = Screenshot.compare(expected, faint)

      assert {:ok, %{pass: true, diff_pixels: 0}} =
               Screenshot.compare(expected, actual,
                 mask: [{0, 0, 1, 1}, {5, 5, 1, 1}],
                 threshold: 0
               )

      assert {:error, "the images differ in size: expected 40×30, actual 4×3"} =
               Screenshot.compare(expected, PNG.encode(:binary.copy(@background, 12), 4, 3))
    end
  end

  describe "in a trace and a flow" do
    test "a failed comparison's images are the step's, shown side by side",
         %{runtime: runtime, dir: dir, opts: opts} do
      File.mkdir_p!(Path.join(dir, "baselines"))
      File.write!(baseline(dir, "home"), PNG.encode(picture([]).pixels, @width, @height))
      trace_dir = Path.join(dir, "trace")
      {:ok, trace} = Trace.start(runtime, path: trace_dir)

      args = %{"screenshot" => "home", "dir" => opts[:dir], "timeout" => 600}

      assert_raise ArgumentError, ~r/96 pixels/, fn -> Trace.run(trace, "expect", args) end
      Trace.stop(trace)

      {:ok, %{steps: [step]}} = Trace.read(trace_dir)

      assert %{
               "expected" => "shots/0001/home-expected.png",
               "actual" => "shots/0001/home-actual.png",
               "diff" => "shots/0001/home-diff.png"
             } = step["screenshots"]

      assert step["error"] =~ Path.join(trace_dir, "shots/0001/home-diff.png")

      html = File.read!(Path.join(trace_dir, "index.html"))

      for kind <- ~w(expected actual diff) do
        assert html =~ ~s(<img src="shots/0001/home-#{kind}.png")
        assert File.exists?(Path.join(trace_dir, "shots/0001/home-#{kind}.png"))
      end
    end

    test "a flow replays a screenshot expectation, and in update mode rewrites the baseline",
         %{runtime: runtime, dir: dir, opts: opts} do
      File.mkdir_p!(Path.join(dir, "baselines"))
      File.write!(baseline(dir, "home"), PNG.encode(picture([]).pixels, @width, @height))

      {:ok, flow} =
        Flow.parse(
          [
            %{
              "cmd" => "expect",
              "args" => %{"screenshot" => "home", "dir" => opts[:dir], "timeout" => 400}
            }
          ],
          "home"
        )

      assert %{passed: false, failed: %{error: error}} =
               Flow.run(runtime, flow, health: false, trace: Path.join(dir, "flow-trace"))

      assert error =~ "96 pixels"

      assert %{passed: true} = Flow.run(runtime, flow, health: false, update_screenshots: true)
      assert %{passed: true} = Flow.run(runtime, flow, health: false)
    end
  end

  defp pixel(%{width: width, pixels: pixels}, {x, y}),
    do: binary_part(pixels, (y * width + x) * 4, 4)
end
