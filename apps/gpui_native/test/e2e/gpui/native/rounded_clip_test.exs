defmodule GPUI.Native.RoundedClipE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  setup context do
    Desktop.setup(context, [])
  end

  @moduletag :e2e

  @white {255, 255, 255}
  @red {255, 0, 0}
  @blue {0, 0, 255}
  @green {0, 128, 0}

  defmodule CornersView do
    use GPUI.View

    # A red picture and a blue panel filling rounded, overflow-hidden frames, a picture
    # rounded itself, lines painted along a rounded frame's edges, and a pill and a circle
    # filled by a painted line, on white: each one's corners must show the white behind.
    @impl GPUI.View
    def render(_assigns) do
      # The frames' shape at twice their size, so the picture fills them exactly and
      # isn't magnified on a 2x display.
      red = GPUI.Raster.new(200, 120, :binary.copy(<<255, 0, 0, 255>>, 200 * 120))

      # An outline of 6 px lines along the frame's edges, as an app outlines what it
      # found in a picture.
      outline =
        for {x1, y1, x2, y2} <- [
              {0, 0, 100, 0},
              {100, 0, 100, 60},
              {100, 60, 0, 60},
              {0, 60, 0, 0}
            ],
            do: %{type: :line, x1: x1, y1: y1, x2: x2, y2: y2, width: 6, color: 0x008000FF}

      # A line as wide as the frame is high fills it.
      fill = fn width ->
        [%{type: :line, x1: 0, y1: 20, x2: width, y2: 20, width: 40, color: 0x008000FF}]
      end

      ~GPUI"""
      <div class="relative w-full h-full bg-[#ffffff]">
        <div id="clipped-img" class="absolute top-[20px] left-[20px] w-[100px] h-[60px] rounded-[16px] overflow-hidden">
          <img raster={red} label="Clipped picture" class="w-[100px] h-[60px]" />
        </div>
        <img id="rounded-img" raster={red} label="Rounded picture"
          class="absolute top-[20px] left-[160px] w-[100px] h-[60px] rounded-[16px]" />
        <div id="clipped-panel" class="absolute top-[110px] left-[20px] w-[100px] h-[60px] rounded-[16px] overflow-hidden">
          <div class="w-full h-full bg-[#0000ff]"></div>
        </div>
        <div id="clipped-path" class="absolute top-[110px] left-[160px] w-[100px] h-[60px] rounded-[16px] overflow-hidden">
          <GPUI.UI.paint id="outline" commands={outline} class="absolute inset-0" />
        </div>
        <div id="clipped-pill" class="absolute top-[195px] left-[20px] w-[100px] h-[40px] rounded-[20px] overflow-hidden">
          <GPUI.UI.paint id="pill" commands={fill.(100)} class="absolute inset-0" />
        </div>
        <div id="clipped-circle" class="absolute top-[195px] left-[160px] w-[40px] h-[40px] rounded-[20px] overflow-hidden">
          <GPUI.UI.paint id="circle" commands={fill.(40)} class="absolute inset-0" />
        </div>
      </div>
      """
    end
  end

  defmodule CornersApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(300, 260)
           root(CornersView, [])
         end
       ]}
    end
  end

  test "rounded overflow-hidden frames and rounded-* round the pictures and panels inside",
       %{desktop: desktop} do
    title = "GPUI Rounded Clip E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: CornersApp, args: %{title: title})

    for {target, fill} <- [{"clipped-img", @red}, {"rounded-img", @red}, {"clipped-panel", @blue}] do
      %{png: png, width: width, height: height} =
        Inspector.screenshot(runtime, nil, target: target)

      assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(png)
      image = {width, pixels}
      scale = width / 100

      # Each corner pixel is outside the 16 px arc; 16 px in from it is inside.
      for {x, y} <- [{0, 0}, {width - 1, 0}, {0, height - 1}, {width - 1, height - 1}] do
        assert_pixel(image, {x, y}, @white, target)
      end

      for {x, y} <- [{16, 16}, {84, 16}, {16, 44}, {84, 44}, {50, 0.5}, {0.5, 30}] do
        assert_pixel(image, {trunc(x * scale), trunc(y * scale)}, fill, target)
      end
    end
  end

  test "lines painted inside a rounded overflow-hidden frame are clipped to its corners",
       %{desktop: desktop} do
    title = "GPUI Rounded Clip E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: CornersApp, args: %{title: title})
    target = "clipped-path"

    %{png: png, width: width, height: height} = Inspector.screenshot(runtime, nil, target: target)
    assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(png)
    image = {width, pixels}
    scale = width / 100
    at = fn {x, y} -> {trunc(x * scale), trunc(y * scale)} end

    # The corner pixels and the lines' crossings (2 px in from each corner, outside the
    # 16 px arc) show the white behind; the square corners of the outline are gone.
    for {x, y} <- [{0, 0}, {width - 1, 0}, {0, height - 1}, {width - 1, height - 1}] do
      assert_pixel(image, {x, y}, @white, target)
    end

    for point <- [{2, 2}, {97.5, 2}, {2, 57.5}, {97.5, 57.5}, {50, 30}] do
      assert_pixel(image, at.(point), @white, target)
    end

    # The lines stay along the straight edges and inside the arcs.
    for point <- [{50, 1}, {1, 30}, {98.5, 30}, {50, 58.5}, {16, 1.5}, {1.5, 16}, {84, 58.5}] do
      assert_pixel(image, at.(point), @green, target)
    end
  end

  test "a path filling a pill or a circle is clipped to its arcs, and only to them",
       %{desktop: desktop} do
    title = "GPUI Rounded Clip E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: CornersApp, args: %{title: title})

    for {target, size, inside, outside} <- [
          {"clipped-pill", 100, [{50, 20}, {3, 20}, {97, 20}, {20, 3}, {80, 37}],
           [{2, 2}, {98, 2}, {2, 38}, {98, 38}]},
          {"clipped-circle", 40, [{20, 20}, {3, 20}, {37, 20}, {20, 3}, {20, 37}],
           [{2, 2}, {38, 2}, {2, 38}, {38, 38}]}
        ] do
      %{png: png, width: width, height: height} =
        Inspector.screenshot(runtime, nil, target: target)

      assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(png)
      image = {width, pixels}
      scale = width / size
      at = fn {x, y} -> {trunc(x * scale), trunc(y * scale)} end

      for point <- inside, do: assert_pixel(image, at.(point), @green, target)
      for point <- outside, do: assert_pixel(image, at.(point), @white, target)
    end
  end

  defp assert_pixel({width, pixels}, {x, y}, {r, g, b}, target) do
    <<pr, pg, pb>> = binary_part(pixels, (y * width + x) * 4, 3)

    assert Enum.all?(Enum.zip([pr, pg, pb], [r, g, b]), fn {got, want} -> abs(got - want) <= 8 end),
           "#{target}: expected #{inspect({r, g, b})} at pixel #{inspect({x, y})}, " <>
             "got #{inspect({pr, pg, pb})}"
  end
end
