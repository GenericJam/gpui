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

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex flex-col w-full h-full p-[24px] bg-[#0000ff]">
        <div id="swatch" class="w-[60px] h-[40px] bg-[#ff0000]"></div>
      </div>
      """
    end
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

    assert {:ok, %{png: png, width: width, height: height, scale: scale}} =
             GPUI.Runtime.capture_window(runtime, window_id)

    # The whole content area, in pixels (the platform may round the requested size).
    assert_in_delta layout.width, @width, 2
    assert_in_delta layout.height, @height, 2
    assert {width, height} == {round(layout.width * scale), round(layout.height * scale)}
    image = decode!(png, width, height)
    assert_color(image, {swatch.x + 30, swatch.y + 20}, scale, {255, 0, 0})
    assert_color(image, {swatch.x + 30, swatch.y + 60}, scale, {0, 0, 255})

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

  defp decode!(png, width, height) do
    assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(png)
    {width, pixels}
  end

  # The pixel at a point in window (or crop) points.
  defp assert_color({width, pixels}, {x, y}, scale, {r, g, b}) do
    offset = (trunc(y * scale) * width + trunc(x * scale)) * 4
    <<pr, pg, pb>> = binary_part(pixels, offset, 3)

    assert Enum.all?(Enum.zip([pr, pg, pb], [r, g, b]), fn {got, want} -> abs(got - want) <= 2 end),
           "expected #{inspect({r, g, b})} at #{inspect({x, y})}, got #{inspect({pr, pg, pb})}"
  end
end
