defmodule GPUI.Test.Native.DataTableTest do
  use GPUI.Test, native: [size: {480, 260}]

  defmodule TableView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <UI.data_table
        id="records"
        label="Records"
        selected={assigns.selected}
        selected_column={assigns.selected_column}
        sort_column={assigns.sort_column}
        sort_direction={assigns.sort_direction}
        total_count={3}
        offset={0}
        item_height={44}
        header_height={40}
        phx-change="row_selected"
        phx-activate="row_activated"
        phx-cell-change="cell_selected"
        phx-sort="table_sorted"
        class="h-[220px]"
      >
        <UI.table_column id="name" label="Name" width={220} sortable={true} />
        <UI.table_column id="memory" label="Memory" width={140} sortable={true} />
        <UI.table_row id="alpha"><text>alpha</text><text>1 KB</text></UI.table_row>
        <UI.table_row id="disabled" disabled={true}><text>disabled</text><text>2 KB</text></UI.table_row>
        <UI.table_row id="omega"><text>omega</text><text>3 KB</text></UI.table_row>
      </UI.data_table>
      """
    end
  end

  defp render_table(ui, opts \\ []) do
    render(
      ui,
      TableView,
      Keyword.merge(
        [
          selected: "alpha",
          selected_column: "name",
          sort_column: "name",
          sort_direction: "ascending"
        ],
        opts
      )
    )
  end

  test "keyboard row navigation skips disabled rows", %{ui: ui} do
    render_table(ui)
    focus(ui, "records")
    press(ui, :arrow_down)

    assert_receive {:gpui, ^ui, {:event, %{type: :change, event: "row_selected", value: "omega"}}}

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :change, event: "cell_selected", value: ["omega", "name"]}}}
  end

  test "Enter activates the selected row once, however long it is held; Space only selects it",
       %{ui: ui} do
    render_table(ui)
    focus(ui, "records")
    press(ui, :space)

    assert_receive {:gpui, ^ui, {:event, %{event: "row_selected", value: "alpha"}}}
    refute_received {:gpui, ^ui, {:event, %{event: "row_activated"}}}

    press(ui, :enter, repeat: 3)
    settle(ui)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :change, event: "row_activated", value: "alpha"}}}

    refute_received {:gpui, ^ui, {:event, %{event: "row_activated"}}}
  end

  test "Enter activates nothing on a disabled row", %{ui: ui} do
    render_table(ui, selected: "disabled")
    focus(ui, "records")
    press(ui, :enter)
    settle(ui)
    refute_received {:gpui, ^ui, {:event, %{event: "row_activated"}}}
  end

  test "keyboard cell navigation emits controlled row and column IDs", %{ui: ui} do
    render_table(ui)
    focus(ui, "records")
    press(ui, :arrow_right)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :change, event: "cell_selected", value: ["alpha", "memory"]}}}

    render_table(ui, selected_column: "memory")
    focus(ui, "records")
    press(ui, :arrow_left)

    assert_receive {:gpui, ^ui,
                    {:event, %{type: :change, event: "cell_selected", value: ["alpha", "name"]}}}
  end

  defmodule NarrowView do
    use GPUI.View

    alias GPUI.UI

    @impl GPUI.View
    def render(assigns) do
      ~GPUI"""
      <UI.data_table id="narrow" label="Narrow" total_count={1} cell_padding={assigns.padding} phx-cell-change="cell_selected" phx-change="row_selected" class="w-[300px] h-[120px]">
        <UI.table_column id="mark" label="M" width={24} />
        <UI.table_column id="name" label="Name" width={100} />
        <UI.table_column id="flag" label="F" width={24} align="right" />
        <UI.table_row id="one">
          <div id="mark-one" class="w-[8px] h-[8px] shrink-0"></div>
          <div id="name-one" class="w-full h-[8px]"></div>
          <div id="flag-one" class="w-[8px] h-[8px] shrink-0"></div>
        </UI.table_row>
      </UI.data_table>
      """
    end
  end

  test "columns of 24 points keep their place, their padding and their clicks", %{ui: ui} do
    render(ui, NarrowView, padding: 8)
    settle(ui)

    assert %{x: 8.0, width: 8.0} = bounds(ui, "mark-one")
    assert %{x: 32.0, width: 84.0} = bounds(ui, "name-one")
    assert %{x: 132.0, width: 8.0} = bounds(ui, "flag-one")

    %{y: y} = bounds(ui, "mark-one")

    for {x, column} <- [{1, "mark"}, {23, "mark"}, {25, "name"}, {125, "flag"}, {147, "flag"}] do
      click(ui, {x, y})
      assert_receive {:gpui, ^ui, {:event, %{event: "cell_selected", value: ["one", ^column]}}}
    end

    # Without padding the content has the whole column.
    render(ui, NarrowView, padding: 0)
    settle(ui)
    assert %{x: 24.0, width: 100.0} = bounds(ui, "name-one")
  end
end
