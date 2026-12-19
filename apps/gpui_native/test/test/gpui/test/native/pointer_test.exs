defmodule GPUI.Test.Native.PointerTest do
  use GPUI.Test, native: [size: {400, 300}]

  defmodule PointerView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex w-full h-full p-[40px]">
        <div id="pad" class="relative w-[200px] h-[100px]" phx-pointer="pad">
          <div class="w-[50px] h-[50px]" />
        </div>
      </div>
      """
    end
  end

  test "a drag that starts on the container reports down, moves and up relative to it", %{
    ui: ui
  } do
    render(ui, PointerView, [])
    settle(ui)
    %{x: x, y: y} = bounds(ui, "pad")
    # Ends outside the container: a drag may overshoot and is still reported.
    drag(ui, {x + 10, y + 20}, {x + 250, y + 30})

    # Natively [phase, x, y, width, height]: phase 0 down, 1 move, 2 up.
    assert [[0, 10, 20, 200, 100] | rest] = facts(ui)
    assert List.last(rest) == [2, 250, 30, 200, 100]
    assert Enum.all?(Enum.drop(rest, -1), &match?([1 | _], &1))
  end

  test "a drag that starts outside the container reports nothing", %{ui: ui} do
    render(ui, PointerView, [])
    settle(ui)
    %{x: x, y: y} = bounds(ui, "pad")
    drag(ui, {x - 20, y + 20}, {x + 50, y + 20})
    refute_receive {:gpui, ^ui, {:event, %{type: :pointer}}}
  end

  defmodule NestedClickView do
    use GPUI.View

    @impl GPUI.View
    def render(_assigns) do
      ~GPUI"""
      <div class="flex w-full h-full p-[40px]">
        <div id="row" class="flex w-[300px] h-[60px] p-[10px]" phx-click="row_clicked">
          <div id="action" class="w-[60px] h-[40px]" phx-click="action_clicked" />
        </div>
      </div>
      """
    end
  end

  # As phx-click in LiveView: a button inside a clickable row doesn't click the row too.
  test "a click reaches only the innermost clickable element", %{ui: ui} do
    render(ui, NestedClickView, [])
    settle(ui)

    click(ui, "action")
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "action_clicked"}}}
    refute_receive {:gpui, ^ui, {:event, %{type: :click, event: "row_clicked"}}}

    %{x: x, y: y} = bounds(ui, "row")
    click(ui, {x + 200, y + 30})
    assert_receive {:gpui, ^ui, {:event, %{type: :click, event: "row_clicked"}}}
    refute_received {:gpui, ^ui, {:event, %{type: :click, event: "action_clicked"}}}
  end

  defp facts(ui) do
    receive do
      {:gpui, ^ui, {:event, %{type: :pointer, event: "pad", value: value}}} ->
        [Enum.map(value, &round/1) | facts(ui)]
    after
      200 -> []
    end
  end
end
