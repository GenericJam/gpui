defmodule GPUI.Native.ImageAtlasEdgeE2ETest do
  use ExUnit.Case, async: false

  alias GPUI.Inspector
  alias GPUI.TestSupport.Desktop

  import GPUI.TestSupport.Desktop, only: [start_runtime!: 2]

  setup context do
    Desktop.setup(context, [])
  end

  @moduletag :e2e

  @red {255, 0, 0}
  @blue {0, 0, 255}

  defmodule PicturesView do
    use GPUI.View

    # Two tiny pictures of contrasting solid colours share the sprite atlas, magnified
    # 25 times with linear filtering: every edge pixel must be the picture's own colour,
    # not blended with the neighbouring atlas texels.
    @impl GPUI.View
    def render(_assigns) do
      red = GPUI.Raster.new(4, 4, :binary.copy(<<255, 0, 0, 255>>, 16))
      blue = GPUI.Raster.new(4, 4, :binary.copy(<<0, 0, 255, 255>>, 16))

      ~GPUI"""
      <div class="relative w-full h-full bg-[#ffffff]">
        <img id="red-picture" raster={red} label="Red picture"
          class="absolute top-[20px] left-[20px] w-[100px] h-[100px]" />
        <img id="blue-picture" raster={blue} label="Blue picture"
          class="absolute top-[20px] left-[160px] w-[100px] h-[100px]" />
      </div>
      """
    end
  end

  defmodule PicturesApp do
    use GPUI.Application

    @impl GPUI.Application
    def mount(%{title: title}) do
      {:ok,
       [
         window title do
           size(300, 160)
           root(PicturesView, [])
         end
       ]}
    end
  end

  test "magnified pictures keep their own colour up to every edge", %{desktop: desktop} do
    title = "GPUI Image Atlas Edge E2E #{System.unique_integer([:positive])}"
    runtime = start_runtime!(desktop, app: PicturesApp, args: %{title: title})

    for {target, fill} <- [{"red-picture", @red}, {"blue-picture", @blue}] do
      %{png: png, width: width, height: height} =
        Inspector.screenshot(runtime, nil, target: target)

      assert {:ok, ^width, ^height, pixels} = GPUI.Native.Backend.decode_image(png)
      image = {width, pixels}
      mid_x = div(width, 2)
      mid_y = div(height, 2)

      for {x, y} <- [
            {0, 0},
            {width - 1, 0},
            {0, height - 1},
            {width - 1, height - 1},
            {mid_x, 0},
            {mid_x, height - 1},
            {0, mid_y},
            {width - 1, mid_y},
            {mid_x, mid_y}
          ] do
        assert_pixel(image, {x, y}, fill, target)
      end
    end
  end

  defp assert_pixel({width, pixels}, {x, y}, {r, g, b}, target) do
    <<pr, pg, pb>> = binary_part(pixels, (y * width + x) * 4, 3)

    assert Enum.all?(Enum.zip([pr, pg, pb], [r, g, b]), fn {got, want} -> abs(got - want) <= 8 end),
           "#{target}: expected #{inspect({r, g, b})} at pixel #{inspect({x, y})}, " <>
             "got #{inspect({pr, pg, pb})}"
  end
end
