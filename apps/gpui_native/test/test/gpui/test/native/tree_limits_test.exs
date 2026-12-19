defmodule GPUI.Test.Native.TreeLimitsTest do
  use GPUI.Test, native: [size: {400, 300}]

  defmodule NestedView do
    use GPUI.View

    @impl GPUI.View
    def render(%{depth: depth}) do
      Enum.reduce(1..depth, %GPUI.Element{type: :div, attrs: [id: "innermost"]}, fn _level,
                                                                                    child ->
        %GPUI.Element{type: :div, children: [child]}
      end)
    end
  end

  defmodule ObserversView do
    use GPUI.View

    @impl GPUI.View
    def render(%{rows: rows}) do
      children =
        for index <- 1..rows do
          %GPUI.Element{
            type: :div,
            attrs: [id: "row-#{index}", class: "w-[4px] h-[1px]", "phx-bounds-change": "row"]
          }
        end

      %GPUI.Element{type: :div, attrs: [class: "flex flex-wrap w-[400px]"], children: children}
    end
  end

  # The native limit is 220 levels of payload; the harness wraps a view in up to three.
  test "a tree just under the nesting limit renders", %{ui: ui} do
    render(ui, NestedView, %{depth: 217})

    assert %{width: _} = bounds(ui, "innermost")
  end

  test "a tree nested too deep is rejected with a clear error instead of crashing", %{ui: ui} do
    for depth <- [221, 5_000] do
      assert_raise GPUI.Test.NativeError, ~r/native_tree_too_deep/, fn ->
        render(ui, NestedView, %{depth: depth})
      end
    end

    render(ui, NestedView, %{depth: 3})
    assert %{width: _} = bounds(ui, "innermost")
  end

  test "every bounds observer reports, past 256 element ids", %{ui: ui} do
    render(ui, ObserversView, %{rows: 300})

    for index <- 1..300 do
      id = "row-#{index}"
      assert_receive {:gpui, ^ui, {:event, %{type: :bounds, event: "row", value: %{id: ^id}}}}
    end
  end
end
