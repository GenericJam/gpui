defmodule GPUI.Native.PanZoomE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.{Inspector, Runtime}
  alias GPUI.Inspector.{Model, Recorder, Recording, Server}
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  @moduletag :e2e
  @moduletag timeout: 120_000

  setup context do
    Desktop.setup(context, [])
  end

  # A scanned page as CaraScan shows one: fitted to a 400×300 viewport (half its size),
  # the view kept in assigns, a Fit button and the zoom shown as a percentage.
  defmodule PageView do
    use GPUI.View

    alias GPUI.UI

    @fitted %{pan_x: 0.0, pan_y: 0.0, scale: 1.0}

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full gap-2 p-2 bg-white text-slate-900">
        <div class="flex items-center gap-2">
          <UI.button id="fit" label="Fit" size="sm" phx-click="fit" />
          <text id="zoom">Zoom {round(assigns.zoom * 100)}%</text>
        </div>
        <UI.pan_zoom id="page" label="Scanned page" class="w-[400px] h-[300px] bg-slate-200"
          content_width={800} content_height={600}
          pan_x={assigns.pan_x} pan_y={assigns.pan_y} scale={assigns.scale}
          phx-change="view">
          <div id="paper" class="w-full h-full bg-[#f8fafc]"><text>Invoice 2026-0412</text></div>
        </UI.pan_zoom>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("view", %{value: [pan_x, pan_y, scale, zoom]}, assigns),
      do: {:noreply, %{assigns | pan_x: pan_x, pan_y: pan_y, scale: scale, zoom: zoom}}

    def handle_event("fit", _event, assigns),
      do: {:noreply, assigns |> Map.merge(@fitted) |> Map.put(:zoom, 0.5)}

    @doc false
    def fitted, do: Map.put(@fitted, :zoom, 0.5)
  end

  defmodule PageApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(_args) do
      {:ok,
       [
         window "GPUI Pan Zoom E2E #{System.unique_integer([:positive])}" do
           size(440, 380)
           root(PageView, PageView.fitted())
         end
       ]}
    end
  end

  setup %{desktop: desktop} do
    runtime = start_runtime!(desktop, app: PageApp)
    Inspector.settle(runtime)
    %{runtime: runtime}
  end

  defp view(runtime) do
    [%{pan_zoom: view}] = Inspector.find(runtime, test_id: "page")
    view
  end

  defp sent(%{events: events}),
    do: for(%{event: "view", value: value} <- events, do: value)

  test "the layout reports the viewport's view and zoom", %{runtime: runtime} do
    assert [%{role: "group", name: "Scanned page", value: "50%", features: features}] =
             Inspector.find(runtime, test_id: "page")

    assert "pan_zoom" in features
    assert %{pan_x: +0.0, pan_y: +0.0, scale: 1.0, zoom: 0.5} = view(runtime)
    assert %{pass: true} = Inspector.expect(runtime, "page", value: "50%")
  end

  test "a pinch zooms around the pointer and the view keeps the change", %{runtime: runtime} do
    result = Inspector.pinch(runtime, "page", 2.0)

    assert [[+0.0, +0.0, 2.0, 1.0]] = sent(result)
    assert %{pan_zoom: %{scale: 2.0, zoom: 1.0}} = result
    assert %{scale: 2.0, zoom: 1.0} = Inspector.assigns(runtime)
    assert %{pass: true} = Inspector.expect(runtime, "zoom", text: "Zoom 100%")
    assert %{pass: true} = Inspector.expect(runtime, "page", value: "100%")

    # Around a point 100 points left of the centre, that point stays where it is.
    %{x: x, y: y, width: width, height: height} =
      runtime |> Inspector.find(test_id: "page") |> hd()

    at = [x + width / 2 - 100, y + height / 2]
    assert %{pan_zoom: %{pan_x: pan_x, scale: 4.0}} = Inspector.pinch(runtime, at, 2.0)
    assert_in_delta pan_x, 100, 0.01

    # A cancelled pinch puts the view back where it started.
    cancelled = Inspector.pinch(runtime, "page", 1.5, cancel: true, steps: 3)
    assert [_, _, _, last] = sent(cancelled)
    assert [^pan_x, +0.0, 4.0, 2.0] = last
    assert %{pan_zoom: %{scale: 4.0}} = cancelled
  end

  test "the wheel pans; with Ctrl or Cmd it zooms", %{runtime: runtime} do
    assert [[+0.0, -50.0, 1.0, 0.5]] = runtime |> Inspector.scroll("page", {0, 50}) |> sent()
    assert %{pan_y: -50.0} = Inspector.assigns(runtime)

    zoomed = Inspector.scroll(runtime, "page", {0, -100}, modifiers: ["primary"])
    assert [[_x, _y, scale, _zoom]] = sent(zoomed)
    assert_in_delta scale, :math.exp(0.2), 1.0e-6
  end

  test "dragging the content pans it", %{runtime: runtime} do
    %{x: x, y: y, width: width, height: height} =
      runtime |> Inspector.find(test_id: "page") |> hd()

    to = [x + width / 2 + 60, y + height / 2 + 40]
    result = Inspector.drag(runtime, "page", to)

    assert [pan_x, pan_y, 1.0, 0.5] = List.last(sent(result))
    assert_in_delta pan_x, 60, 0.01
    assert_in_delta pan_y, 40, 0.01
  end

  test "a double-click shows actual size, another fits the page again; the view can fit it",
       %{runtime: runtime} do
    assert [[+0.0, +0.0, 2.0, 1.0]] = runtime |> Inspector.dblclick("page") |> sent()
    assert %{pass: true} = Inspector.expect(runtime, "page", value: "100%")

    assert [[+0.0, +0.0, 1.0, 0.5]] = runtime |> Inspector.dblclick("page") |> sent()
    assert %{pass: true} = Inspector.expect(runtime, "page", value: "50%")

    # The view moves it: zoomed and panned, the app's Fit button fits it again.
    Inspector.pinch(runtime, "page", 3.0)
    Inspector.scroll(runtime, "page", {40, 20})
    assert %{scale: 3.0, pan_x: -40.0} = view(runtime)

    assert [] = runtime |> Inspector.click("fit") |> sent()
    assert %{pan_x: +0.0, pan_y: +0.0, scale: 1.0, zoom: 0.5} = view(runtime)
    assert %{pass: true} = Inspector.expect(runtime, "page", value: "50%")
  end

  describe "a recorded zoom gesture replays to the view it reached" do
    # Ctrl + wheel turns past the zoom a single turn may make: one step per turn.
    test "Ctrl + wheel turns", %{runtime: runtime} do
      {x, y} = off_centre(runtime)
      turn = fn dy -> observed(runtime, "scroll", {x, y}, dy: dy, modifiers: ["ctrl"]) end

      assert {live, replayed, [%{"cmd" => "scroll"}, %{"cmd" => "scroll"}]} =
               live_and_replayed(runtime, &fit/1, [turn.(20), turn.(25)])

      assert_in_delta live.scale, :math.exp(0.4), 1.0e-6
      assert_same_view(live, replayed)
    end

    test "a pinch off the centre", %{runtime: runtime} do
      point = off_centre(runtime)

      pinch = [
        observed(runtime, "pinch", point, key: "start"),
        observed(runtime, "pinch", point, key: "move", dx: 1.0),
        observed(runtime, "pinch", point, key: "end")
      ]

      assert {live, replayed, [%{"cmd" => "pinch"}]} = live_and_replayed(runtime, &fit/1, pinch)
      assert %{scale: 2.0, pan_x: 100.0} = live
      assert_same_view(live, replayed)
    end

    test "a pinch that turns back at the largest zoom", %{runtime: runtime} do
      at_max = fn runtime ->
        fit(runtime)
        Inspector.pinch(runtime, "page", 10.0)
      end

      point = off_centre(runtime)

      pinch = [
        observed(runtime, "pinch", point, key: "start"),
        observed(runtime, "pinch", point, key: "move", dx: 1.0),
        observed(runtime, "pinch", point, key: "move", dx: -0.5),
        observed(runtime, "pinch", point, key: "end")
      ]

      assert {live, replayed, [%{"cmd" => "pinch", "args" => %{"factor" => [2.0, 0.5]}}]} =
               live_and_replayed(runtime, at_max, pinch)

      assert live.scale == 5.0
      assert_same_view(live, replayed)
    end

    test "a double-click off the centre", %{runtime: runtime} do
      point = off_centre(runtime)

      clicks =
        for count <- [1, 2],
            kind <- ["down", "up"],
            do: observed(runtime, kind, point, button: "left", clicks: count)

      assert {live, replayed, [%{"cmd" => "dblclick"}]} =
               live_and_replayed(runtime, &fit/1, clicks)

      assert %{scale: 2.0, pan_x: 100.0} = live
      assert_same_view(live, replayed)
    end
  end

  defp fit(runtime), do: Inspector.click(runtime, "fit")

  # 100 points left of the viewport's centre.
  defp off_centre(runtime) do
    [%{x: x, y: y, width: width, height: height}] = Inspector.find(runtime, test_id: "page")
    {x + width / 2 - 100, y + height / 2}
  end

  defp window_id(runtime), do: hd(Inspector.windows(runtime)).id

  # Input as the display reports what a person did (`c:GPUI.Display.observe_input/2`).
  defp observed(runtime, kind, {x, y}, fields) do
    Map.merge(
      %{
        window_id: window_id(runtime),
        kind: kind,
        x: x,
        y: y,
        button: "",
        clicks: 0,
        modifiers: [],
        key: "",
        text: nil,
        dx: 0.0,
        dy: 0.0,
        paths: [],
        frame: 0,
        value: nil
      },
      Map.new(fields)
    )
  end

  # Delivers `inputs` as the person did, then from `start` again replays the steps the
  # recorder writes for them: the views each ended at, and those steps.
  defp live_and_replayed(runtime, start, inputs) do
    window_id = window_id(runtime)
    start.(runtime)
    model = model(runtime, window_id)

    for input <- inputs do
      :ok = Runtime.inject_input(runtime, window_id, injected(input))
      Inspector.settle(runtime)
    end

    live = view(runtime)

    steps =
      inputs
      |> Enum.reduce(Recording.new(), &Recording.add(&2, Recorder.resolve(model, &1, window_id)))
      |> Recording.steps()

    start.(runtime)
    Enum.each(steps, &Server.run(runtime, &1["cmd"], &1["args"]))
    {live, view(runtime), steps}
  end

  defp injected(%{kind: "scroll"} = input),
    do: %{
      kind: "scroll",
      x: input.x,
      y: input.y,
      delta_x: input.dx,
      delta_y: input.dy,
      modifiers: input.modifiers
    }

  defp injected(%{kind: "pinch"} = input),
    do: %{kind: "pinch", x: input.x, y: input.y, key: input.key, delta_x: input.dx}

  defp injected(input),
    do: %{kind: input.kind, x: input.x, y: input.y, button: input.button, clicks: input.clicks}

  defp model(runtime, window_id) do
    {:ok, snapshot} = Runtime.snapshot(runtime)
    window = Enum.find(snapshot.windows, &(&1.id == window_id))
    {:ok, layout} = Runtime.inspect_layout(runtime, window_id)
    Model.build(layout, window.root.tree)
  end

  defp assert_same_view(live, replayed) do
    for key <- [:pan_x, :pan_y, :scale] do
      assert_in_delta Map.fetch!(live, key), Map.fetch!(replayed, key), 0.01, "#{key}"
    end
  end
end
