defmodule GPUI.Native.UIScaleE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop
  alias GPUI.TestSupport.Desktop.HeadlessProcess

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 3]

  @moduletag :e2e
  @moduletag timeout: 60_000

  setup context do
    endpoint =
      Path.join(System.tmp_dir!(), "gpui-ui-scale-#{System.unique_integer([:positive])}.json")

    System.put_env("GPUI_INSPECT_FILE", endpoint)
    Application.put_env(:gpui, :inspect, true)

    on_exit(fn ->
      Application.delete_env(:gpui, :inspect)
      System.delete_env("GPUI_INSPECT_FILE")
      File.rm(endpoint)
    end)

    Desktop.setup(context, [])
  end

  defmodule ScaledView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[10px] gap-[10px] bg-slate-900 text-white">
        <div id="box" class="w-[100px] h-[40px] rounded-[4px] border-[2px] border-white" phx-bounds-change="box-bounds" />
        <button id="press" class="flex items-center px-[8px] h-[30px] text-[16px] bg-slate-700" phx-click="pressed">
          <text id="label">Press</text>
        </button>
        <text id="count">Pressed {assigns.presses}</text>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("pressed", _event, assigns),
      do: {:noreply, %{assigns | presses: assigns.presses + 1}}

    def handle_event("box-bounds", %{value: bounds}, assigns) do
      box = {bounds.width, bounds.height}
      {:noreply, %{assigns | box: box, box_space: bounds.coordinate_space}}
    end

    @impl GPUI.View
    def handle_info({:ui_scale, scale}, assigns),
      do: {:noreply, Map.update(assigns, :scales, [scale], &(&1 ++ [scale]))}
  end

  defmodule ScaledApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI UI Scale E2E #{System.unique_integer([:positive])}" do
           size(480, 360)
           root(ScaledView, presses: 0, box: nil, box_space: nil, scales: [])
         end
       ]}
    end
  end

  defmodule SizedView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div id="content" class="w-full h-full bg-slate-900" />
      """
    end
  end

  defmodule SizedApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI UI Scale Sizes E2E #{System.unique_integer([:positive])}" do
           size(300, 200)
           min_size(200, 150)
           root(SizedView)
         end
       ]}
    end
  end

  defmodule TitledApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title, size: {width, height}, min_size: {min_width, min_height}}) do
      {:ok,
       [
         window title do
           size(width, height)
           min_size(min_width, min_height)
           root(SizedView)
         end
       ]}
    end
  end

  test "a 1.5 UI scale lays every template length out 1.5 times bigger, in window points",
       %{desktop: desktop} do
    plain = start_runtime!(desktop, ScaledApp, [])
    scaled = start_runtime!(desktop, ScaledApp, display_opts: [ui_scale: 1.5])
    Inspector.settle(plain)
    Inspector.settle(scaled)

    assert %{x: 10.0, y: 10.0, width: 100.0, height: 40.0} = bounds(plain, "box")
    assert %{x: 15.0, y: 15.0, width: 150.0, height: 60.0} = bounds(scaled, "box")

    # Text grows with its box: the label is 1.5 times as tall, and its button holds it.
    plain_label = bounds(plain, "label")
    scaled_label = bounds(scaled, "label")
    assert_in_delta scaled_label.height, plain_label.height * 1.5, 1.0
    assert %{height: 45.0} = button = bounds(scaled, "press")
    assert scaled_label.y >= button.y and scaled_label.y + scaled_label.height <= button.y + 45.0

    # The app hears its own lengths back, labelled as template points: the box is 100 x 40
    # at either scale (at a scale of 1 those are its window points too).
    for runtime <- [plain, scaled] do
      assert %{pass: true} =
               Inspector.expect(runtime, nil, assigns: [:box], equals: {100.0, 40.0})

      assert %{pass: true} =
               Inspector.expect(runtime, nil, assigns: [:box_space], equals: "template_points")
    end

    # The inspector works in window points: a press inside the scaled button reaches it.
    point = {button.x + button.width / 2, button.y + 40.0}
    assert %{handlers: %{"click" => "press"}} = Inspector.at(scaled, point)
    Inspector.click(scaled, point)
    assert %{pass: true} = Inspector.expect(scaled, "count", text: "Pressed 1")
  end

  test "set_ui_scale lays the open windows out again at the new scale", %{desktop: desktop} do
    runtime = start_runtime!(desktop, ScaledApp, [])
    Inspector.settle(runtime)
    assert %{width: 100.0, height: 40.0} = bounds(runtime, "box")

    display = :sys.get_state(runtime).display
    assert :ok = GPUI.Display.Native.set_ui_scale(display, 2)
    Inspector.settle(runtime)

    assert %{x: 20.0, width: 200.0, height: 80.0} = bounds(runtime, "box")
    assert %{pass: true} = Inspector.expect(runtime, nil, assigns: [:box], equals: {100.0, 40.0})
  end

  test "a window's size and minimum size are template points, scaled with the UI scale",
       %{desktop: desktop} do
    runtime = start_runtime!(desktop, SizedApp, display_opts: [ui_scale: 2])
    Inspector.settle(runtime)
    assert %{width: 600.0, height: 400.0} = bounds(runtime, "content")

    # At 3 the minimum is 600 x 450: the window, 600 x 400, grows to it.
    assert %{ui_scale: 3.0, system: false} = Inspector.ui_scale(runtime, 3)
    assert %{width: 600.0, height: 450.0} = bounds(runtime, "content")
  end

  test "a window the UI scale makes larger than the screen opens, and grows, inside it",
       %{desktop: desktop} do
    title = "GPUI UI Scale Large E2E #{System.unique_integer([:positive])}"
    # Larger than common screens even before the scale: 3000 x 2100 window points at 1.5.
    args = %{title: title, size: {2000, 1400}, min_size: {1400, 900}}
    runtime = start_runtime!(desktop, TitledApp, args: args, display_opts: [ui_scale: 1.5])

    Inspector.settle(runtime)
    window = Desktop.window!(desktop, title)
    assert_on_screen!(Desktop.window_info!(desktop, window))

    # The inspector reports the size it has now, in window points.
    [%{size: [width, height]}] = Inspector.windows(runtime)
    assert %{width: ^width, height: ^height} = bounds(runtime, "content")

    # At 1.75 its minimum, 2450 x 1575, is more than the screen holds: the window grows
    # to what fits and stays on the screen.
    assert %{ui_scale: 1.75} = Inspector.ui_scale(runtime, 1.75)
    Inspector.settle(runtime)
    grown = Desktop.window_info!(desktop, window)
    assert_on_screen!(grown)
    assert grown.frame.width >= width and grown.frame.height >= height
  end

  # Xvfb has no window manager: nothing decorates the window, the work area is the whole
  # screen, and X puts the window's content where GPUI asks.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "a bare X server's placement"
  test "a window larger than the screen opens centered, leaving room for a title bar, and grows no larger",
       %{desktop: desktop} do
    title = "GPUI UI Scale Room E2E #{System.unique_integer([:positive])}"
    # 3000 x 2100 window points at 1.5, its minimum 2100 x 1350: larger than the screen.
    args = %{title: title, size: {2000, 1400}, min_size: {1400, 900}}
    runtime = start_runtime!(desktop, TitledApp, args: args, display_opts: [ui_scale: 1.5])
    Inspector.settle(runtime)
    window = Desktop.window!(desktop, title)
    %{frame: opened, display: %{frame: screen}} = Desktop.window_info!(desktop, window)

    # The screen less an 8-pixel margin all round and 40 pixels for a title bar, with as
    # much room below the window as above it.
    assert {opened.width, opened.height} == {screen.width - 16, screen.height - 56}
    assert opened.y - screen.y == 28
    assert screen.y + screen.height - (opened.y + opened.height) == 28
    assert_inspected_at!(runtime, opened)

    # At 2 its minimum, 2800 x 1800, is still more than the screen holds: it stays the
    # size it opened at, where it is, rather than filling the screen.
    assert %{ui_scale: 2.0} = Inspector.ui_scale(runtime, 2)
    Inspector.settle(runtime)
    assert %{frame: ^opened} = Desktop.window_info!(desktop, window)
    assert Desktop.minimum_size!(desktop, window) == %{width: opened.width, height: opened.height}
    assert_inspected_at!(runtime, opened)
  end

  @tag skip: not match?({:unix, :linux}, :os.type()) && "a bare X server's placement"
  test "a window that grows past the screen's edges moves back inside them, and the inspector follows",
       %{desktop: desktop} do
    title = "GPUI UI Scale Move E2E #{System.unique_integer([:positive])}"
    args = %{title: title, size: {400, 300}, min_size: {400, 300}}
    runtime = start_runtime!(desktop, TitledApp, args: args)
    Inspector.settle(runtime)
    window = Desktop.window!(desktop, title)
    %{frame: opened, display: %{frame: screen}} = Desktop.window_info!(desktop, window)
    assert opened.y - screen.y == screen.y + screen.height - (opened.y + opened.height)
    assert_inspected_at!(runtime, opened)

    # At 8 its minimum, 3200 x 2400, is more than the screen holds: it grows to the room a
    # window opening there gets, moving to 8 pixels in from the edges it would cross.
    assert %{ui_scale: 8.0} = Inspector.ui_scale(runtime, 8)
    Inspector.settle(runtime)
    %{frame: grown} = Desktop.window_info!(desktop, window)

    assert grown == %{
             x: screen.x + 8,
             y: screen.y + 48,
             width: screen.width - 16,
             height: screen.height - 56
           }

    assert_inspected_at!(runtime, grown)
  end

  @tag skip: not match?({:unix, :linux}, :os.type()) && "a bare X server's placement"
  test "a window the UI scale grew goes back when the scale drops, unless the user resized it",
       %{desktop: desktop} do
    title = "GPUI UI Scale Back E2E #{System.unique_integer([:positive])}"
    # Half the window of #48 (1280 x 800, minimum 900 x 600), so its growth fits any screen.
    args = %{title: title, size: {640, 400}, min_size: {450, 300}}
    runtime = start_runtime!(desktop, TitledApp, args: args)
    Inspector.settle(runtime)
    window = Desktop.window!(desktop, title)
    %{frame: opened} = Desktop.window_info!(desktop, window)
    assert %{width: 640, height: 400} = opened

    # At 2 the minimum, 900 x 600, grows it where it is.
    assert %{ui_scale: 2.0} = Inspector.ui_scale(runtime, 2)
    Inspector.settle(runtime)
    grown = %{opened | width: 900, height: 600}
    assert %{frame: ^grown} = Desktop.window_info!(desktop, window)

    # Back at 1: the size and place it had before.
    assert %{ui_scale: 1.0} = Inspector.ui_scale(runtime, 1)
    Inspector.settle(runtime)
    assert %{frame: ^opened} = Desktop.window_info!(desktop, window)
    assert %{width: 450, height: 300} = Desktop.minimum_size!(desktop, window)
    assert_inspected_at!(runtime, opened)

    # Grown again, then resized by the user: back at 1 it keeps the user's size.
    assert %{ui_scale: 2.0} = Inspector.ui_scale(runtime, 2)
    Inspector.settle(runtime)
    assert %{frame: ^grown} = Desktop.window_info!(desktop, window)
    Desktop.resize!(desktop, window, to: {950, 600})
    resized = %{grown | width: 950}
    assert %{frame: ^resized} = Desktop.window_info!(desktop, window)

    assert %{ui_scale: 1.0} = Inspector.ui_scale(runtime, 1)
    Inspector.settle(runtime)
    assert %{frame: ^resized} = Desktop.window_info!(desktop, window)
  end

  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11's WM_NORMAL_HINTS"
  test "the minimum size the window manager enforces follows the UI scale",
       %{desktop: desktop} do
    title = "GPUI UI Scale Minimum E2E #{System.unique_integer([:positive])}"
    args = %{title: title, size: {400, 300}, min_size: {300, 200}}
    runtime = start_runtime!(desktop, TitledApp, args: args, display_opts: [ui_scale: 1.5])
    Inspector.settle(runtime)
    window = Desktop.window!(desktop, title)
    assert %{width: 450, height: 300} = Desktop.minimum_size!(desktop, window)

    # Smaller text: the user can make the window as small as the minimum is now.
    assert %{ui_scale: 1.0} = Inspector.ui_scale(runtime, 1)
    assert %{width: 300, height: 200} = Desktop.minimum_size!(desktop, window)

    # Larger: not below the minimum at that scale.
    assert %{ui_scale: 2.0} = Inspector.ui_scale(runtime, 2)
    assert %{width: 600, height: 400} = Desktop.minimum_size!(desktop, window)
  end

  # GPUI reads the display's scale once per OS process, so the app runs in its own.
  @tag skip: not match?({:unix, :linux}, :os.type()) && "X11's WM_NORMAL_HINTS"
  # Longer than `HeadlessProcess.start!` waits for the app to start.
  @tag timeout: 240_000
  test "the minimum size is in the pixels of a scaled display, and follows a simulated scale",
       %{desktop: desktop} do
    id = System.unique_integer([:positive])
    title = "GPUI Display Scale Minimum E2E #{id}"
    tmp = Path.join(System.tmp_dir!(), "gpui-display-scale-#{id}")
    on_exit(fn -> File.rm_rf(tmp) end)

    wire =
      HeadlessProcess.start!(title, tmp,
        app: "window_states_app.exs",
        headless: false,
        env: [{"GPUI_X11_SCALE_FACTOR", "2"}]
      )

    HeadlessProcess.request!(wire, "settle")
    window = Desktop.window!(desktop, title)

    # 420 x 320 points, at least 210 x 160.
    assert %{frame: %{width: 840, height: 640}} = Desktop.window_info!(desktop, window)
    assert %{width: 420, height: 320} = Desktop.minimum_size!(desktop, window)

    # The window keeps its size in points; so does its minimum.
    for {scale, frame, minimum} <- [
          {1, {420, 320}, {210, 160}},
          {1.5, {630, 480}, {315, 240}},
          {"system", {840, 640}, {420, 320}}
        ] do
      HeadlessProcess.request!(wire, "display_scale", %{"scale" => scale})
      HeadlessProcess.request!(wire, "settle")
      assert %{frame: size} = Desktop.window_info!(desktop, window)
      assert {size.width, size.height} == frame
      size = Desktop.minimum_size!(desktop, window)
      assert {size.width, size.height} == minimum
    end
  end

  test "ui_scale: :system starts at the system's text size and follows a change of it",
       %{desktop: desktop} do
    on_exit(fn -> GPUI.Native.Backend.text_scale("simulate", 0.0) end)
    system = GPUI.Display.Native.system_text_scale()
    following = start_runtime!(desktop, ScaledApp, display_opts: [ui_scale: :system])
    fixed = start_runtime!(desktop, ScaledApp, [])
    Inspector.settle(following)
    Inspector.settle(fixed)

    # The part of the text size the window scale already holds (1.0 but under GNOME's X11
    # session) is not applied again.
    assert %{ui_scale: initial, system: true} = Inspector.ui_scale(following)
    in_window = system / initial
    assert_in_delta bounds(following, "box").width, 100 * initial, 0.01

    # The user makes text 1.5 times bigger: the following app lays out at it and hears it;
    # the other keeps its scale.
    assert %{text_scale: 1.5, simulated: true, ui_scale: bigger, system: true} =
             Inspector.text_scale(following, 1.5)

    assert_in_delta bigger, 1.5 / in_window, 1.0e-9
    assert_in_delta bounds(following, "box").width, 150 / in_window, 0.01
    assert %{pass: true} = Inspector.expect(following, nil, assigns: [:scales], equals: [bigger])
    assert %{width: 100.0} = bounds(fixed, "box")
    assert %{pass: true} = Inspector.expect(fixed, nil, assigns: [:scales], equals: [])

    # Back to the real setting.
    assert %{text_scale: ^system, simulated: false, ui_scale: ^initial} =
             Inspector.text_scale(following, :system)

    assert_in_delta bounds(following, "box").width, 100 * initial, 0.01

    # A scale of its own stops it following; :system follows again.
    assert %{ui_scale: 2.0, system: false} = Inspector.ui_scale(following, 2)
    Inspector.text_scale(following, 1.25)
    assert %{width: 200.0} = bounds(following, "box")
    assert %{ui_scale: following_scale, system: true} = Inspector.ui_scale(following, :system)
    assert_in_delta following_scale, 1.25 / in_window, 1.0e-9
    assert_in_delta bounds(following, "box").width, 125 / in_window, 0.01
  end

  defp assert_on_screen!(%{frame: frame, display: %{frame: screen}}) do
    assert frame.x >= screen.x and frame.y >= screen.y,
           "window #{inspect(frame)} starts outside the screen #{inspect(screen)}"

    assert frame.x + frame.width <= screen.x + screen.width and
             frame.y + frame.height <= screen.y + screen.height,
           "window #{inspect(frame)} ends outside the screen #{inspect(screen)}"
  end

  # The inspector's `windows` gives the window's place as X has it (`xwininfo`'s absolute
  # upper-left corner of its content), in window points.
  defp assert_inspected_at!(runtime, frame) do
    [%{screen: screen, scale: scale}] = Inspector.windows(runtime)
    assert {round(screen.x * scale), round(screen.y * scale)} == {frame.x, frame.y}
  end

  defp bounds(runtime, id) do
    [element] = Inspector.find(runtime, test_id: id)
    Map.take(element, [:x, :y, :width, :height])
  end
end
