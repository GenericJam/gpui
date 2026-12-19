defmodule GPUI.Native.CoveredWindowE2ETest do
  # A window on screen that another window covers entirely (the terminal or editor driving
  # the app, here a larger window opened over it) gets no frames from the system:
  # macOS stops an occluded window's display link. The inspector still reads it as drawn
  # and acts on it (#54); a minimized window still fails saying it doesn't draw.
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 3]

  @moduletag :e2e
  @moduletag timeout: 60_000

  @rounds 10

  setup context do
    endpoint =
      Path.join(System.tmp_dir!(), "gpui-covered-#{System.unique_integer([:positive])}.json")

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  defmodule CounterView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[10px] gap-[10px] bg-slate-900 text-white">
        <button id="press" class="flex items-center px-[8px] h-[30px] bg-slate-700" phx-click="pressed">
          <text>Press</text>
        </button>
        <text id="count">Pressed {assigns.presses}</text>
        <div :if={rem(assigns.presses, 2) == 1} id="odd" class="w-[60px] h-[20px] bg-amber-500" />
        <button id="minimize" class="w-[80px] h-[30px] bg-slate-700" window_control="minimize">
          <text>Minimize</text>
        </button>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("pressed", _event, assigns),
      do: {:noreply, %{assigns | presses: assigns.presses + 1}}

    @impl GPUI.View
    def handle_info(:bump, assigns), do: {:noreply, %{assigns | presses: assigns.presses + 1}}
  end

  defmodule CounterApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title, size: {width, height}}) do
      {:ok,
       [
         window title do
           size(width, height)
           root(CounterView, presses: 0)
         end
       ]}
    end
  end

  test "a window another covers entirely draws what it reads and acts on", %{desktop: desktop} do
    covered_title = "GPUI Covered E2E #{System.unique_integer([:positive])}"
    cover_title = "GPUI Cover E2E #{System.unique_integer([:positive])}"
    covered = start_runtime!(desktop, CounterApp, args: %{title: covered_title, size: {360, 240}})
    Inspector.settle(covered)
    cover = start_runtime!(desktop, CounterApp, args: %{title: cover_title, size: {600, 440}})
    Inspector.settle(cover)

    # Centered on the same display, the cover is over all of it, rounded corners and
    # shadow included: macOS counts a window whose corners or shadow show as visible.
    covered_frame = Desktop.window_info!(desktop, Desktop.window!(desktop, covered_title)).frame
    cover_frame = Desktop.window_info!(desktop, Desktop.window!(desktop, cover_title)).frame
    assert_over!(cover_frame, covered_frame)

    [%{id: window_id}] = GPUI.Runtime.snapshot!(covered).windows

    # Each change, the view's own or an action's, is read as the frame that drew it: the
    # element it adds or removes is there or gone at once.
    for round <- 1..@rounds do
      {:ok, _snapshot} = GPUI.Runtime.send_view(covered, window_id, :bump)
      presses = 2 * round - 1
      assert [_odd] = Inspector.find(covered, test_id: "odd")
      assert %{pass: true} = Inspector.expect(covered, "#count", text: "Pressed #{presses}")

      assert %{effect: %{verdict: verdict}} = Inspector.click(covered, "#press")
      refute verdict =~ "no effect"
      assert [] = Inspector.find(covered, test_id: "odd")
      assert %{pass: true} = Inspector.expect(covered, "#count", text: "Pressed #{presses + 1}")
    end

    # The input went to the covered window alone.
    assert %{pass: true} = Inspector.expect(cover, "#count", text: "Pressed 0")
  end

  # X11 without a window manager (Xvfb) has nobody to minimize a window.
  @tag skip: not match?({:unix, :darwin}, :os.type()) && "minimizing needs a window manager"
  test "a minimized window still fails a read saying it doesn't draw", %{desktop: desktop} do
    title = "GPUI Minimized E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, CounterApp, args: %{title: title, size: {360, 240}})
    Inspector.settle(runtime)
    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows

    Inspector.click(runtime, "#minimize")
    await_off_screen!(desktop, title, System.monotonic_time(:millisecond) + 5_000)

    {:ok, _snapshot} = GPUI.Runtime.send_view(runtime, window_id, :bump)

    assert_raise ArgumentError, ~r/hadn't drawn its latest change.*minimized/, fn ->
      Inspector.find(runtime, test_id: "odd")
    end
  end

  defp assert_over!(top, under) do
    assert top.x < under.x and top.y < under.y and
             top.x + top.width > under.x + under.width and
             top.y + top.height > under.y + under.height,
           "window #{inspect(top)} doesn't cover #{inspect(under)}"
  end

  defp await_off_screen!(desktop, title, deadline) do
    case Desktop.window_presence!(desktop, System.pid(), title) do
      %{window: :off_screen} ->
        :ok

      presence ->
        if System.monotonic_time(:millisecond) > deadline,
          do:
            flunk(
              "window #{inspect(title)} still on screen after minimizing: #{inspect(presence)}"
            )

        Process.sleep(20)
        await_off_screen!(desktop, title, deadline)
    end
  end
end
