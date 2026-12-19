defmodule GPUI.Test.Native.StateStyleTest do
  use GPUI.Test, native: [size: {360, 160}]

  defmodule View do
    use GPUI.View

    @impl GPUI.View
    def render(%{states: states}) do
      ~GPUI"""
      <div id="row" class="flex gap-2 p-2" style={[group: "row"]}>
        <div id="box" class="w-[80px] h-[24px]" style={[states: states]}></div>
        <div id="hidden" class="w-[40px] h-[24px]" style={[visibility: :hidden]}></div>
        <div id="after" class="w-[40px] h-[24px]"></div>
      </div>
      """
    end
  end

  test "the style keyword takes state styles as the states map Tailwind variants build",
       %{ui: ui} do
    render(ui, View, %{
      states: %{
        :hover => %{background: {:rgb, 0xDBEAFE}, color: [:rgb, 0x1D4ED8]},
        :active => %{opacity: 0.5},
        :focus_visible => %{border_color: {:rgba, 0x2563EBFF}},
        :focus_within => %{background: {:rgb, 0xFEF3C7}},
        {:group_hover, "row"} => %{visibility: :visible},
        :group_active => %{border_color: {:rgb, 0}}
      }
    })

    hover(ui, "box")
    assert %{width: 80.0, height: 24.0} = bounds(ui, "box")
  end

  test "a hidden element keeps its place in the layout", %{ui: ui} do
    render(ui, View, %{states: %{}})

    hidden = bounds(ui, "hidden")
    after_hidden = bounds(ui, "after")
    assert hidden.width == 40.0
    assert_in_delta after_hidden.x - hidden.x, 40 + 8, 0.01
  end

  # A refused tree fails the render, which ends the session: one per test.
  for {name, states} <- [
        {"a state that moves things", %{hover: %{padding: {:px, 4.0}}}},
        {"a border width in a state", %{hover: %{border_width: {:px, 2.0}}}},
        {"an unknown state", %{pressed: %{opacity: 0.5}}},
        {"an opacity past 1", %{hover: %{opacity: 2.0}}},
        {"a second group for one state",
         %{{:group_hover, "a"} => %{opacity: 0.5}, {:group_hover, "b"} => %{opacity: 0.5}}},
        {"a group name with a space", %{{:group_hover, "not a name"} => %{opacity: 0.5}}}
      ] do
    @states states
    @tag :capture_log
    test "#{name} is refused", %{ui: ui} do
      assert_raise GPUI.Test.NativeError, fn -> render(ui, View, %{states: @states}) end
    end
  end
end
