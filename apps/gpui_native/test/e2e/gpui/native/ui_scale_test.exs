defmodule GPUI.Native.UIScaleE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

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
  end

  defmodule ScaledApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI UI Scale E2E #{System.unique_integer([:positive])}" do
           size(480, 360)
           root(ScaledView, presses: 0, box: nil, box_space: nil)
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

  defp bounds(runtime, id) do
    [element] = Inspector.find(runtime, test_id: id)
    Map.take(element, [:x, :y, :width, :height])
  end
end
