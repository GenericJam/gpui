defmodule GPUI.Native.ClockE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  # A repeating spinner, an enter transition replayed on demand, and a text input.
  defmodule AnimatedView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-[360px] h-[260px] gap-3 p-4 bg-slate-900 text-white">
        <UI.input id="name" label="Name" value={assigns.name} phx-change="name_changed" />
        <UI.progress id={"spinner-#{assigns.run}"} label="Waiting" indeterminate={true} />
        <button id="replay" class="w-[120px] h-[32px] bg-blue-600 text-white" phx-click="replay">
          Replay
        </button>
        <div
          id={"panel-#{assigns.run}"}
          class="w-[200px] h-[40px] bg-green-600"
          motion_request={assigns.run}
          motion_duration={600}
          motion_from_x={-120}
          motion_from_opacity={0.0}
        >
        </div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("replay", _event, assigns), do: {:noreply, %{assigns | run: assigns.run + 1}}

    def handle_event("name_changed", %{value: name}, assigns),
      do: {:noreply, %{assigns | name: name}}
  end

  defmodule AnimatedApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(360, 260)
           root(AnimatedView, run: 1, name: "Ada")
         end
       ]}
    end
  end

  test "the clock freezes, steps, finishes and resumes animations and the caret",
       %{desktop: desktop} do
    title = "GPUI Clock E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: AnimatedApp, args: %{title: title})
    # The clock is the native application's: leave it running for the next test.
    on_exit(fn ->
      {:ok, native} = GPUI.Native.Backend.start_runtime()
      GPUI.Native.Backend.clock(native, "resume", 0, "initial")
      GPUI.Native.Backend.stop_runtime(native)
    end)

    # A caret is drawn only in the active window. Under Xvfb no window manager acts on
    # the app's activation request: the X server gives the window focus instead.
    Inspector.activate(runtime)
    unless active?(runtime), do: Desktop.focus!(desktop, Desktop.window!(desktop, title))

    Inspector.focus(runtime, "name")
    name = element(runtime, "name")

    # Finished: the spinner at its start, the transition at its end, no caret. Nothing
    # changes while time stands still, however long.
    assert %{state: "finished", caret: "hide"} = Inspector.clock(runtime, :finish)
    finished = capture(runtime)
    Process.sleep(1_500)
    assert capture(runtime) == finished

    # The caret is there: drawn steadily, only inside the input, it is the difference.
    assert %{state: "finished", caret: "initial"} =
             Inspector.clock(runtime, :finish, caret: :initial)

    with_caret = capture(runtime)
    assert with_caret != finished
    assert differing_region(finished, with_caret) |> inside?(name, finished.scale)

    # Paused, an animation started now moves exactly as far as time is advanced: the
    # same frame on every run.
    assert %{state: "paused"} = Inspector.clock(runtime, :pause)
    first = replay_and_advance(runtime, 250)
    second = replay_and_advance(runtime, 250)
    assert first.stepped == second.stepped
    assert first.started == second.started
    assert first.stepped != first.started
    assert %{state: "paused"} = Inspector.clock(runtime, :status)

    # Running again, the spinner moves.
    assert %{state: "running", caret: "initial"} = Inspector.clock(runtime, :resume)
    moving = capture(runtime)
    Process.sleep(300)
    Inspector.settle(runtime)
    assert capture(runtime) != moving
  end

  # Starts the transition and a new spinner (both keyed by the run) at the paused time,
  # then moves time forward.
  defp replay_and_advance(runtime, ms) do
    Inspector.click(runtime, "replay")
    Inspector.settle(runtime)
    started = capture(runtime)
    assert %{state: "paused"} = Inspector.clock(runtime, {:advance, ms})
    %{started: started.pixels, stepped: capture(runtime).pixels}
  end

  defp active?(runtime), do: match?([%{focused: true}], Inspector.windows(runtime))

  defp element(runtime, id),
    do: runtime |> Inspector.find(id) |> Enum.find(&(&1.id == id))

  defp capture(runtime) do
    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows

    assert {:ok, %{png: png, width: width, height: height, scale: scale}} =
             GPUI.Runtime.capture_window(runtime, window_id)

    assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(png)
    %{pixels: pixels, width: width, height: height, scale: scale}
  end

  # The bounding box, in pixels, of the pixels that differ between two captures.
  defp differing_region(a, b) do
    points =
      for y <- 0..(a.height - 1),
          x <- 0..(a.width - 1),
          offset = (y * a.width + x) * 4,
          binary_part(a.pixels, offset, 4) != binary_part(b.pixels, offset, 4),
          do: {x, y}

    refute points == []
    {xs, ys} = Enum.unzip(points)
    {Enum.min(xs), Enum.min(ys), Enum.max(xs), Enum.max(ys)}
  end

  defp inside?({left, top, right, bottom}, element, scale) do
    left >= element.x * scale - 1 and top >= element.y * scale - 1 and
      right <= (element.x + element.width) * scale + 1 and
      bottom <= (element.y + element.height) * scale + 1
  end
end
