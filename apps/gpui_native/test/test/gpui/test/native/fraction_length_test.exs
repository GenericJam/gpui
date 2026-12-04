defmodule GPUI.Test.Native.FractionLengthTest do
  use GPUI.Test, native: [size: {400, 200}]

  defmodule View do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex w-[400px] h-[200px]">
        <div id="percent" class="w-[25%] h-[40px]" />
        <div id="fraction" class="w-1/2 h-1/4" />
        <div class="relative w-[100px] h-[100px]">
          <div id="inset" class="absolute left-[50%] top-0 w-[10px] h-[10px]" />
        </div>
      </div>
      """
    end
  end

  test "percentage and fraction lengths lay out natively", %{ui: ui} do
    render(ui, View, %{})

    assert %{width: 100.0, height: 40.0} = bounds(ui, "percent")
    assert %{width: 200.0, height: 50.0} = bounds(ui, "fraction")
    assert %{x: 350.0} = bounds(ui, "inset")
  end
end
