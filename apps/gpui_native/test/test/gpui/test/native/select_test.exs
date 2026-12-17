defmodule GPUI.Test.Native.SelectTest do
  use GPUI.Test, native: [size: {480, 320}]

  defmodule SelectView do
    use GPUI.View

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <div class="flex p-4">
        <div class="w-[120px]">
          <GPUI.UI.select
            id="kind"
            label="Kind"
            value={assigns.value}
            options={[%{value: "short", label: "Short"}, %{value: "long", label: "A much longer option label"}]}
            menu_width={assigns.menu_width}
            phx-change="kind_changed"
          />
        </div>
      </div>
      """
    end
  end

  # Opens the list, then clicks on its first option, `past` points to the right of the
  # select's box: only a list wider than the box is there to take the click.
  defp pick_beyond_the_box(ui, past) do
    %{x: x, y: y, width: width, height: height} = bounds(ui, "kind")
    click(ui, "kind")
    settle(ui)
    click(ui, {x + width + past, y + height + 22})
    settle(ui)
  end

  test "menu_width opens a list wider than its box", %{ui: ui} do
    render(ui, SelectView, value: nil, menu_width: 280)
    settle(ui)

    pick_beyond_the_box(ui, 60)
    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "kind_changed", value: "short"}}}
  end

  test "without menu_width the list is the box's width", %{ui: ui} do
    render(ui, SelectView, value: nil, menu_width: 0)
    settle(ui)

    pick_beyond_the_box(ui, 60)
    refute_receive {:gpui, ^ui, {:event, %{type: :change, event: "kind_changed"}}}, 300
  end
end
