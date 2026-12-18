defmodule GPUI.Test.Native.GapTest do
  use GPUI.Test, native: [size: {400, 200}]

  defmodule View do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex flex-wrap w-[100px] gap-4 gap-x-[10px] gap-y-1">
        <div id="first" class="w-[40px] h-[20px]" />
        <div id="beside" class="w-[40px] h-[20px]" />
        <div id="below" class="w-[40px] h-[20px]" />
      </div>
      """
    end
  end

  test "gap-x and gap-y set the column and row gaps on their own", %{ui: ui} do
    render(ui, View, %{})

    assert %{x: x, y: y} = bounds(ui, "first")
    assert %{x: beside_x, y: ^y} = bounds(ui, "beside")
    assert %{x: ^x, y: below_y} = bounds(ui, "below")
    assert beside_x - x == 50.0
    assert below_y - y == 24.0
  end
end
