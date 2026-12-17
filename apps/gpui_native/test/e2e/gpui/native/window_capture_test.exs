defmodule GPUI.Native.WindowCaptureE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  setup context do
    Desktop.setup(context, [])
  end

  @moduletag :e2e

  # An odd width, so a Linux capture's rows (4 bytes a pixel) need padding to 256 bytes.
  @width 301
  @height 203

  defmodule SwatchView do
    use GPUI.View

    # Markers at the content's corners: a capture must start and end exactly on them.
    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="relative flex flex-col w-full h-full p-[24px] bg-[#0000ff]">
        <div id="swatch" class="w-[60px] h-[40px] bg-[#ff0000]"></div>
        <div id="top-left" class="absolute top-0 left-0 w-[6px] h-[6px] bg-[#00ff00]"></div>
        <div id="bottom-right" class="absolute bottom-0 right-0 w-[6px] h-[6px] bg-[#ffff00]"
          phx-click="corner"></div>
      </div>
      """
    end

    @impl GPUI.View
    def handle_event("corner", _event, assigns), do: {:noreply, assigns}
  end

  defmodule SwatchApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(301, 203)
           root(SwatchView, [])
         end
       ]}
    end
  end

  test "the window renders its own pixels for a screenshot, whole or cropped to an element",
       %{desktop: desktop} do
    title = "GPUI Window Capture E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: SwatchApp, args: %{title: title})
    [%{id: window_id}] = GPUI.Runtime.snapshot!(runtime).windows
    layout = Inspector.layout(runtime)
    swatch = Enum.find(layout.elements, &(&1[:id] == "swatch"))

    # The whole content area (the platform may round the requested size), and nothing
    # else: no client-side decorations around it, nothing of it cut off.
    assert_in_delta layout.width, @width, 2
    assert_in_delta layout.height, @height, 2
    {image, scale} = assert_content_captured(runtime, window_id, layout)
    assert_color(image, {swatch.x + 30, swatch.y + 20}, scale, {255, 0, 0})
    assert_color(image, {swatch.x + 30, swatch.y + 60}, scale, {0, 0, 255})

    # Input lands where the layout says: the corner marker takes the click.
    assert %{events: [%{event: "corner"} | _]} = Inspector.click(runtime, "bottom-right")

    # Resizing sizes the content.
    Inspector.resize(runtime, {360, 250})
    layout = Inspector.layout(runtime)
    assert_in_delta layout.width, 360, 2
    assert_in_delta layout.height, 250, 2
    assert_content_captured(runtime, window_id, layout)

    assert %{png: png, mime: "image/png", width: width, height: height} =
             Inspector.screenshot(runtime, nil, target: "swatch")

    assert {width, height} == {round(60 * scale), round(40 * scale)}
    image = decode!(png, width, height)

    for point <- [{1, 1}, {30, 20}, {58, 38}],
        do: assert_color(image, point, scale, {255, 0, 0})

    path = Path.join(System.tmp_dir!(), "gpui-capture-#{System.unique_integer([:positive])}.png")
    on_exit(fn -> File.rm(path) end)

    assert %{path: ^path, width: ^width, height: ^height} =
             Inspector.screenshot(runtime, path, target: "swatch")

    assert File.read!(path) == png
  end

  # The whole-window capture is the content's pixels: as large as the layout says, its
  # corner pixels the corner markers' (6 points each) and just inside them the background.
  defp assert_content_captured(runtime, window_id, layout) do
    assert {:ok, %{png: png, width: width, height: height, scale: scale}} =
             GPUI.Runtime.capture_window(runtime, window_id)

    assert {width, height} == {round(layout.width * scale), round(layout.height * scale)}
    assert %{x: +0.0, y: +0.0} = Enum.find(layout.elements, &(&1[:id] == "top-left"))

    assert %{x: x, y: y, width: 6.0, height: 6.0} =
             Enum.find(layout.elements, &(&1[:id] == "bottom-right"))

    assert {x + 6, y + 6} == {layout.width, layout.height}

    image = decode!(png, width, height)
    inside = round(6 * scale)
    assert_pixel(image, {0, 0}, {0, 255, 0})
    assert_pixel(image, {inside, inside}, {0, 0, 255})
    assert_pixel(image, {width - 1, height - 1}, {255, 255, 0})
    assert_pixel(image, {width - 1 - inside, height - 1 - inside}, {0, 0, 255})
    {image, scale}
  end

  defp decode!(png, width, height) do
    assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(png)
    {width, pixels}
  end

  # The pixel at a point in content (or crop) points.
  defp assert_color(image, {x, y}, scale, rgb),
    do: assert_pixel(image, {trunc(x * scale), trunc(y * scale)}, rgb)

  defp assert_pixel({width, pixels}, {x, y}, {r, g, b}) do
    <<pr, pg, pb>> = binary_part(pixels, (y * width + x) * 4, 3)

    assert Enum.all?(Enum.zip([pr, pg, pb], [r, g, b]), fn {got, want} -> abs(got - want) <= 2 end),
           "expected #{inspect({r, g, b})} at pixel #{inspect({x, y})}, got #{inspect({pr, pg, pb})}"
  end
end
